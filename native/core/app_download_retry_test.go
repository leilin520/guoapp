package core

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"
)

func downloadRetryTestManager(t *testing.T) *nativeDownloads {
	t.Helper()
	oldBase, oldMax := downloadRetryBaseDelay, downloadRetryMaxDelay
	downloadRetryBaseDelay, downloadRetryMaxDelay = time.Millisecond, 5*time.Millisecond
	t.Cleanup(func() { downloadRetryBaseDelay, downloadRetryMaxDelay = oldBase, oldMax })
	return &nativeDownloads{engine: &nativeEngine{downloader: &Downloader{client: &http.Client{}}}}
}

// flakyMediaServer 首次请求写一半断开，之后按 Range 正常续传。
func flakyMediaServer(t *testing.T, body []byte, etag string) (*httptest.Server, func() []string) {
	t.Helper()
	var mu sync.Mutex
	ranges := []string{}
	server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		mu.Lock()
		ranges = append(ranges, request.Header.Get("Range"))
		attempt := len(ranges)
		mu.Unlock()
		if etag != "" {
			writer.Header().Set("ETag", etag)
		}
		writer.Header().Set("Content-Type", "video/mp4")
		if attempt == 1 {
			writer.Header().Set("Content-Length", fmt.Sprint(len(body)))
			writer.WriteHeader(http.StatusOK)
			_, _ = writer.Write(body[:len(body)/2])
			if flusher, ok := writer.(http.Flusher); ok {
				flusher.Flush()
			}
			if hijacker, ok := writer.(http.Hijacker); ok {
				if conn, _, err := hijacker.Hijack(); err == nil {
					_ = conn.Close()
				}
			}
			return
		}
		http.ServeContent(writer, request, "media.mp4", time.Time{}, bytes.NewReader(body))
	}))
	t.Cleanup(server.Close)
	return server, func() []string {
		mu.Lock()
		defer mu.Unlock()
		return append([]string{}, ranges...)
	}
}

func TestDownloadFileResumesAfterDisconnect(t *testing.T) {
	manager := downloadRetryTestManager(t)
	body := bytes.Repeat([]byte("y"), 16384)
	server, ranges := flakyMediaServer(t, body, `"v1"`)
	target := filepath.Join(t.TempDir(), "media.mp4")
	size, err := manager.downloadFile(t.Context(), server.URL+"/media.mp4", "", target, false, func(int64, int64) {})
	if err != nil || size != int64(len(body)) {
		t.Fatalf("downloadFile size=%d err=%v", size, err)
	}
	got, err := os.ReadFile(target)
	if err != nil || !bytes.Equal(got, body) {
		t.Fatalf("downloaded content mismatch err=%v", err)
	}
	if got := ranges(); len(got) != 2 || got[1] != fmt.Sprintf("bytes=%d-", len(body)/2) {
		t.Fatalf("ranges = %v, want resume from %d", got, len(body)/2)
	}
}

func TestDownloadSegmentResumesAndCleansMetadata(t *testing.T) {
	manager := downloadRetryTestManager(t)
	body := bytes.Repeat([]byte("z"), 8192)
	server, ranges := flakyMediaServer(t, body, "")
	target := filepath.Join(t.TempDir(), "seg.ts")
	size, err := manager.downloadSegment(t.Context(), server.URL+"/seg.ts", "", target, false)
	if err != nil || size != int64(len(body)) {
		t.Fatalf("downloadSegment size=%d err=%v", size, err)
	}
	if got := ranges(); len(got) != 2 || got[1] != fmt.Sprintf("bytes=%d-", len(body)/2) {
		t.Fatalf("ranges = %v, want resume from %d", got, len(body)/2)
	}
	for _, leftover := range []string{target + ".part", target + ".json"} {
		if _, err := os.Stat(leftover); !os.IsNotExist(err) {
			t.Fatalf("leftover %s after segment complete", leftover)
		}
	}
}

// 无 ETag/Last-Modified 时靠总长校验续传（旧实现直接从头下）。
func TestDownloadResumeWithoutValidator(t *testing.T) {
	manager := downloadRetryTestManager(t)
	body := bytes.Repeat([]byte("w"), 8192)
	var mu sync.Mutex
	ranges := []string{}
	server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		mu.Lock()
		ranges = append(ranges, request.Header.Get("Range"))
		mu.Unlock()
		writer.Header().Set("Content-Type", "video/mp4")
		http.ServeContent(writer, request, "media.mp4", time.Time{}, bytes.NewReader(body))
	}))
	t.Cleanup(server.Close)

	dir := t.TempDir()
	target := filepath.Join(dir, "media.mp4")
	address := server.URL + "/media.mp4"
	if err := os.WriteFile(target+".part", body[:3000], 0o600); err != nil {
		t.Fatal(err)
	}
	metadata, _ := json.Marshal(nativeDownloadFileState{URL: address, Total: int64(len(body))})
	if err := os.WriteFile(target+".json", metadata, 0o600); err != nil {
		t.Fatal(err)
	}
	size, err := manager.downloadFile(t.Context(), address, "", target, false, func(int64, int64) {})
	if err != nil || size != int64(len(body)) {
		t.Fatalf("downloadFile size=%d err=%v", size, err)
	}
	mu.Lock()
	defer mu.Unlock()
	if len(ranges) != 1 || ranges[0] != "bytes=3000-" {
		t.Fatalf("ranges = %v, want single resume from 3000", ranges)
	}
}

func TestDownloadRetriesTransientStatusOnly(t *testing.T) {
	manager := downloadRetryTestManager(t)
	body := []byte("hello-media")
	var mu sync.Mutex
	hits := 0
	server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		mu.Lock()
		hits++
		attempt := hits
		mu.Unlock()
		if request.URL.Path == "/gone.mp4" {
			http.NotFound(writer, request)
			return
		}
		if attempt <= 2 {
			writer.WriteHeader(http.StatusBadGateway)
			return
		}
		writer.Header().Set("Content-Type", "video/mp4")
		_, _ = writer.Write(body)
	}))
	t.Cleanup(server.Close)

	target := filepath.Join(t.TempDir(), "media.mp4")
	if _, err := manager.downloadFile(t.Context(), server.URL+"/media.mp4", "", target, false, func(int64, int64) {}); err != nil {
		t.Fatalf("downloadFile after 502s: %v", err)
	}
	mu.Lock()
	if hits != 3 {
		t.Fatalf("hits = %d, want 3 (2 failures + success)", hits)
	}
	hits = 0
	mu.Unlock()
	target = filepath.Join(t.TempDir(), "gone.mp4")
	if _, err := manager.downloadFile(t.Context(), server.URL+"/gone.mp4", "", target, false, func(int64, int64) {}); err == nil {
		t.Fatal("404 download should fail")
	}
	mu.Lock()
	defer mu.Unlock()
	if hits != 1 {
		t.Fatalf("404 hits = %d, want 1 (no retry)", hits)
	}
}

func TestDownloadRetryDelay(t *testing.T) {
	oldBase, oldMax := downloadRetryBaseDelay, downloadRetryMaxDelay
	downloadRetryBaseDelay, downloadRetryMaxDelay = time.Second, 30*time.Second
	t.Cleanup(func() { downloadRetryBaseDelay, downloadRetryMaxDelay = oldBase, oldMax })
	if delay := downloadRetryDelay(0, 0); delay < time.Second || delay > 1500*time.Millisecond {
		t.Fatalf("first delay = %v", delay)
	}
	if delay := downloadRetryDelay(10, 0); delay < 30*time.Second || delay > 45*time.Second {
		t.Fatalf("capped delay = %v", delay)
	}
	if delay := downloadRetryDelay(0, 20*time.Second); delay != 20*time.Second {
		t.Fatalf("retry-after delay = %v", delay)
	}
}
