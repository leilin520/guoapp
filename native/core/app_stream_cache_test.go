package core

import (
	"bytes"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

func streamCacheTestServer(t *testing.T, segments int) (*httptest.Server, func(string) int) {
	t.Helper()
	var mu sync.Mutex
	hits := map[string]int{}
	server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		mu.Lock()
		hits[request.URL.Path]++
		mu.Unlock()
		if request.URL.Path == "/index.m3u8" {
			var builder strings.Builder
			builder.WriteString("#EXTM3U\n#EXT-X-TARGETDURATION:4\n")
			for index := 0; index < segments; index++ {
				fmt.Fprintf(&builder, "#EXTINF:4,\nseg%d.ts\n", index)
			}
			builder.WriteString("#EXT-X-ENDLIST\n")
			writer.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
			_, _ = io.WriteString(writer, builder.String())
			return
		}
		var index int
		if _, err := fmt.Sscanf(request.URL.Path, "/seg%d.ts", &index); err != nil {
			http.NotFound(writer, request)
			return
		}
		body := bytes.Repeat([]byte{byte('a' + index)}, 4096)
		writer.Header().Set("Content-Type", "video/MP2T")
		http.ServeContent(writer, request, "seg.ts", time.Time{}, bytes.NewReader(body))
	}))
	t.Cleanup(server.Close)
	return server, func(path string) int {
		mu.Lock()
		defer mu.Unlock()
		return hits[path]
	}
}

func TestStreamCachePrefetchHitAndRelease(t *testing.T) {
	upstream, hits := streamCacheTestServer(t, 8)
	cacheDir := t.TempDir()
	downloader := &Downloader{client: &http.Client{}, cfg: Config{cacheDir: cacheDir}}
	stream, err := newNativeStreamServer(downloader)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = stream.server.Close() })
	entry, token := stream.nativeOpen("", ProviderMedia{URL: upstream.URL + "/index.m3u8"})

	client := &http.Client{Timeout: 10 * time.Second}
	response, err := client.Get(entry)
	if err != nil {
		t.Fatal(err)
	}
	playlist, err := io.ReadAll(response.Body)
	response.Body.Close()
	if err != nil || response.StatusCode != http.StatusOK {
		t.Fatalf("playlist status=%d err=%v", response.StatusCode, err)
	}
	segmentURLs := []string{}
	for _, line := range strings.Split(string(playlist), "\n") {
		if strings.HasPrefix(line, "http://127.0.0.1") {
			segmentURLs = append(segmentURLs, line)
		}
	}
	if len(segmentURLs) != 8 {
		t.Fatalf("rewritten segments = %d, playlist:\n%s", len(segmentURLs), playlist)
	}

	// 播首片：内容正确，并触发向前预取 seg1..seg6（不含 seg7）。
	response, err = client.Get(segmentURLs[0])
	if err != nil {
		t.Fatal(err)
	}
	body, err := io.ReadAll(response.Body)
	response.Body.Close()
	if err != nil || len(body) != 4096 || body[0] != 'a' {
		t.Fatalf("seg0 len=%d err=%v", len(body), err)
	}
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		prefetched := true
		for index := 1; index <= 6; index++ {
			if hits(fmt.Sprintf("/seg%d.ts", index)) == 0 {
				prefetched = false
			}
		}
		if prefetched {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	for index := 1; index <= 6; index++ {
		if hits(fmt.Sprintf("/seg%d.ts", index)) != 1 {
			t.Fatalf("seg%d upstream hits = %d, want 1 (prefetched once)", index, hits(fmt.Sprintf("/seg%d.ts", index)))
		}
	}
	if hits("/seg7.ts") != 0 {
		t.Fatalf("seg7 should not be prefetched yet, hits=%d", hits("/seg7.ts"))
	}

	// 回看已缓存分片 + Range 请求都不再打上游。
	request, _ := http.NewRequest(http.MethodGet, segmentURLs[3], nil)
	request.Header.Set("Range", "bytes=10-19")
	response, err = client.Do(request)
	if err != nil {
		t.Fatal(err)
	}
	body, err = io.ReadAll(response.Body)
	response.Body.Close()
	if err != nil || response.StatusCode != http.StatusPartialContent || len(body) != 10 || body[0] != 'd' {
		t.Fatalf("range seg3 status=%d len=%d err=%v", response.StatusCode, len(body), err)
	}
	if hits("/seg3.ts") != 1 {
		t.Fatalf("seg3 upstream hits = %d, want 1 (cache hit)", hits("/seg3.ts"))
	}

	// 退出播放器释放会话：缓存目录删除。
	sessionDir := filepath.Join(cacheDir, "stream-cache", token)
	if _, err := os.Stat(sessionDir); err != nil {
		t.Fatalf("session cache dir missing before release: %v", err)
	}
	stream.nativeRelease(token)
	if _, err := os.Stat(sessionDir); !os.IsNotExist(err) {
		t.Fatalf("session cache dir still exists after release: %v", err)
	}
}

func TestStreamCacheSegmentResumeAfterDisconnect(t *testing.T) {
	oldDelay := streamCacheRetryDelay
	streamCacheRetryDelay = time.Millisecond
	t.Cleanup(func() { streamCacheRetryDelay = oldDelay })

	body := bytes.Repeat([]byte("x"), 8192)
	var mu sync.Mutex
	ranges := []string{}
	upstream := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		mu.Lock()
		ranges = append(ranges, request.Header.Get("Range"))
		attempt := len(ranges)
		mu.Unlock()
		if request.URL.Path == "/index.m3u8" {
			writer.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
			_, _ = io.WriteString(writer, "#EXTM3U\n#EXTINF:4,\nseg0.ts\n#EXT-X-ENDLIST\n")
			return
		}
		writer.Header().Set("Content-Type", "video/MP2T")
		if attempt == 2 {
			// 首次分片请求：写一半后断开连接。
			writer.Header().Set("Content-Length", fmt.Sprint(len(body)))
			writer.WriteHeader(http.StatusOK)
			_, _ = writer.Write(body[:len(body)/2])
			if flusher, ok := writer.(http.Flusher); ok {
				flusher.Flush()
			}
			if hijacker, ok := writer.(http.Hijacker); ok {
				conn, _, err := hijacker.Hijack()
				if err == nil {
					_ = conn.Close()
				}
			}
			return
		}
		http.ServeContent(writer, request, "seg.ts", time.Time{}, bytes.NewReader(body))
	}))
	t.Cleanup(upstream.Close)

	downloader := &Downloader{client: &http.Client{}, cfg: Config{cacheDir: t.TempDir()}}
	stream, err := newNativeStreamServer(downloader)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = stream.server.Close() })
	entry, token := stream.nativeOpen("", ProviderMedia{URL: upstream.URL + "/index.m3u8"})
	defer stream.nativeRelease(token)

	client := &http.Client{Timeout: 10 * time.Second}
	response, err := client.Get(entry)
	if err != nil {
		t.Fatal(err)
	}
	playlist, _ := io.ReadAll(response.Body)
	response.Body.Close()
	segmentURL := ""
	for _, line := range strings.Split(string(playlist), "\n") {
		if strings.HasPrefix(line, "http://127.0.0.1") {
			segmentURL = line
		}
	}
	if segmentURL == "" {
		t.Fatalf("no segment in playlist:\n%s", playlist)
	}
	response, err = client.Get(segmentURL)
	if err != nil {
		t.Fatal(err)
	}
	got, err := io.ReadAll(response.Body)
	response.Body.Close()
	if err != nil || !bytes.Equal(got, body) {
		t.Fatalf("segment len=%d err=%v, want full %d after resume", len(got), err, len(body))
	}
	mu.Lock()
	defer mu.Unlock()
	// ranges[0] 是播放列表，之后是分片首次 + 续传。
	if len(ranges) != 3 || ranges[2] != fmt.Sprintf("bytes=%d-", len(body)/2) {
		t.Fatalf("upstream ranges = %v, want resume from %d", ranges, len(body)/2)
	}
}

func TestParseStreamRange(t *testing.T) {
	cases := []struct {
		header     string
		total      int64
		start, end int64
		ranged, ok bool
	}{
		{"", 100, 0, -1, false, true},
		{"bytes=0-9", 100, 0, 9, true, true},
		{"bytes=10-", 100, 10, -1, true, true},
		{"bytes=-10", 100, 90, 99, true, true},
		{"bytes=90-999", 100, 90, 99, true, true},
		{"bytes=0-1,5-6", 100, 0, -1, true, false},
		{"bytes=abc-", 100, 0, -1, true, false},
		{"bytes=-10", -1, 0, -1, true, false},
	}
	for _, testCase := range cases {
		start, end, ranged, ok := parseStreamRange(testCase.header, testCase.total)
		if start != testCase.start || end != testCase.end || ranged != testCase.ranged || ok != testCase.ok {
			t.Errorf("parseStreamRange(%q,%d) = %d,%d,%v,%v want %d,%d,%v,%v",
				testCase.header, testCase.total, start, end, ranged, ok,
				testCase.start, testCase.end, testCase.ranged, testCase.ok)
		}
	}
}
