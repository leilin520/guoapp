package core

import (
	"bytes"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestPlaybackCacheKeyStripsSignatureParams(t *testing.T) {
	signed1, ok := playbackCacheKey("https://cdn.example.com/v/movie.mp4?lk3s=aaa&x-expires=111&x-signature=one&quality=hd")
	if !ok {
		t.Fatal("signed URL rejected")
	}
	signed2, ok := playbackCacheKey("https://CDN.example.com:443/v/movie.mp4?quality=hd&x-signature=two&x-expires=222&lk3s=bbb")
	if !ok || signed1 != signed2 {
		t.Fatalf("signature rotation changed key: %s vs %s", signed1, signed2)
	}
	other, _ := playbackCacheKey("https://cdn.example.com/v/movie.mp4?quality=sd&x-signature=one")
	if other == signed1 {
		t.Fatal("content param quality should distinguish key")
	}
	if _, ok := playbackCacheKey("https://user:pass@cdn.example.com/v/movie.mp4"); ok {
		t.Fatal("userinfo URL should not be cacheable")
	}
	if _, ok := playbackCacheKey("ftp://cdn.example.com/v/movie.mp4"); ok {
		t.Fatal("non-http URL should not be cacheable")
	}
}

func TestPlaybackCacheResponseCacheable(t *testing.T) {
	cases := []struct {
		header http.Header
		want   bool
	}{
		{http.Header{}, true},
		{http.Header{"Cache-Control": {"public, max-age=3600"}}, true},
		{http.Header{"Cache-Control": {"no-store"}}, false},
		{http.Header{"Cache-Control": {"private"}}, false},
		{http.Header{"Cache-Control": {"no-cache"}}, false},
		{http.Header{"Set-Cookie": {"sid=1"}}, false},
		{http.Header{"Vary": {"Cookie"}}, false},
		{http.Header{"Vary": {"Accept-Encoding"}}, true},
	}
	for _, tc := range cases {
		if got := playbackCacheResponseCacheable(tc.header); got != tc.want {
			t.Fatalf("cacheable(%v) = %v, want %v", tc.header, got, tc.want)
		}
	}
	if strongETag(`W/"abc"`) || !strongETag(`"abc"`) || strongETag("abc") {
		t.Fatal("strongETag misjudged")
	}
}

func TestPlaybackCacheSettingsDefaultAndValidate(t *testing.T) {
	if got := defaultResourceSettings().PlaybackCacheMiB; got != 512 {
		t.Fatalf("default PlaybackCacheMiB = %d, want 512", got)
	}
	for _, mib := range []int{0, 64, 512, 16384} {
		settings := defaultResourceSettings()
		settings.PlaybackCacheMiB = mib
		if err := settings.validate(); err != nil {
			t.Fatalf("validate(%d) = %v", mib, err)
		}
	}
	for _, mib := range []int{-1, 16385} {
		settings := defaultResourceSettings()
		settings.PlaybackCacheMiB = mib
		if err := settings.validate(); err == nil {
			t.Fatalf("validate(%d) should fail", mib)
		}
	}
	downloader := &Downloader{}
	if got := downloader.playbackCacheCapacityBytes(); got != 512<<20 {
		t.Fatalf("unset capacity = %d, want 512MiB", got)
	}
	downloader.setPlaybackCacheMiB(0)
	if got := downloader.playbackCacheCapacityBytes(); got != 0 {
		t.Fatalf("disabled capacity = %d, want 0", got)
	}
}

// playbackRangeServer 是带强 ETag 的 Range 媒体服务器，
// 记录请求次数，可切换版本（ETag+内容）。
type playbackRangeServer struct {
	mu      sync.Mutex
	hits    int
	etag    string
	content []byte
}

func (server *playbackRangeServer) handler(writer http.ResponseWriter, request *http.Request) {
	server.mu.Lock()
	server.hits++
	etag, content := server.etag, server.content
	server.mu.Unlock()
	total := int64(len(content))
	writer.Header().Set("ETag", etag)
	writer.Header().Set("Content-Type", "video/mp4")
	writer.Header().Set("Accept-Ranges", "bytes")
	if ifRange := request.Header.Get("If-Range"); ifRange != "" && ifRange != etag {
		writer.Header().Set("Content-Length", strconv.FormatInt(total, 10))
		writer.WriteHeader(http.StatusOK)
		_, _ = writer.Write(content)
		return
	}
	start, end, ranged, ok := parseStreamRange(request.Header.Get("Range"), total)
	if !ranged || !ok {
		writer.Header().Set("Content-Length", strconv.FormatInt(total, 10))
		writer.WriteHeader(http.StatusOK)
		_, _ = writer.Write(content)
		return
	}
	if start >= total {
		writer.Header().Set("Content-Range", fmt.Sprintf("bytes */%d", total))
		writer.WriteHeader(http.StatusRequestedRangeNotSatisfiable)
		return
	}
	if end < 0 || end >= total {
		end = total - 1
	}
	writer.Header().Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", start, end, total))
	writer.Header().Set("Content-Length", strconv.FormatInt(end-start+1, 10))
	writer.WriteHeader(http.StatusPartialContent)
	_, _ = writer.Write(content[start : end+1])
}

func (server *playbackRangeServer) hitCount() int {
	server.mu.Lock()
	defer server.mu.Unlock()
	return server.hits
}

func playbackTestStream(t *testing.T, cacheDir string) (*nativeStreamServer, *Downloader) {
	t.Helper()
	downloader := &Downloader{client: &http.Client{}, cfg: Config{cacheDir: cacheDir}}
	stream, err := newNativeStreamServer(downloader)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = stream.server.Close() })
	return stream, downloader
}

func playbackGetRange(t *testing.T, address, rangeHeader string) []byte {
	t.Helper()
	request, err := http.NewRequest(http.MethodGet, address, nil)
	if err != nil {
		t.Fatal(err)
	}
	if rangeHeader != "" {
		request.Header.Set("Range", rangeHeader)
	}
	response, err := (&http.Client{Timeout: 10 * time.Second}).Do(request)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	body, err := io.ReadAll(response.Body)
	if err != nil {
		t.Fatal(err)
	}
	if response.StatusCode != http.StatusOK && response.StatusCode != http.StatusPartialContent {
		t.Fatalf("status = %d, body = %q", response.StatusCode, body)
	}
	return body
}

// waitPlaybackChunk 等 chunk 落盘登记完成：客户端读满
// 响应体时服务端可能还在补完 chunk 的剩余字节。
func waitPlaybackChunk(t *testing.T, downloader *Downloader, address string, index int64) {
	t.Helper()
	key, ok := playbackCacheKey(address)
	if !ok {
		t.Fatal("bad address")
	}
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		if meta := downloader.playbackCache().loadMeta(key); meta != nil {
			if _, found := meta.Chunks[index]; found {
				return
			}
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("chunk %d of %s not stored in time", index, address)
}

func TestPlaybackDiskCacheMediaRangeHitGapAndVersionProbe(t *testing.T) {
	content := make([]byte, 2<<20+12345)
	for index := range content {
		content[index] = byte(index % 251)
	}
	media := &playbackRangeServer{etag: `"v1"`, content: content}
	upstream := httptest.NewServer(http.HandlerFunc(media.handler))
	t.Cleanup(upstream.Close)

	cacheDir := t.TempDir()
	stream, downloader := playbackTestStream(t, cacheDir)

	// 冷 miss：请求前 1000 字节，落盘 chunk0。
	entry, token := stream.nativeOpen("", ProviderMedia{URL: upstream.URL + "/movie.mp4?x-signature=one"})
	body := playbackGetRange(t, entry, "bytes=0-999")
	if !bytes.Equal(body, content[:1000]) {
		t.Fatal("cold range body mismatch")
	}
	if got := media.hitCount(); got != 1 {
		t.Fatalf("upstream hits after cold = %d, want 1", got)
	}
	waitPlaybackChunk(t, downloader, upstream.URL+"/movie.mp4", 0)
	stream.nativeRelease(token)

	// 新会话 + 签名轮换：同 chunk 命中读盘，不打上游。
	entry, token = stream.nativeOpen("", ProviderMedia{URL: upstream.URL + "/movie.mp4?x-signature=two"})
	body = playbackGetRange(t, entry, "bytes=500-1499")
	if !bytes.Equal(body, content[500:1500]) {
		t.Fatal("hit range body mismatch")
	}
	if got := media.hitCount(); got != 1 {
		t.Fatalf("upstream hits after hit = %d, want 1", got)
	}

	// 缺口补齐：chunk2 未缓存，补齐后内容正确。
	gapStart := int64(2 << 20)
	body = playbackGetRange(t, entry, fmt.Sprintf("bytes=%d-%d", gapStart, gapStart+99))
	if !bytes.Equal(body, content[gapStart:gapStart+100]) {
		t.Fatal("gap range body mismatch")
	}
	if got := media.hitCount(); got != 2 {
		t.Fatalf("upstream hits after gap = %d, want 2", got)
	}
	waitPlaybackChunk(t, downloader, upstream.URL+"/movie.mp4", 2)
	stream.nativeRelease(token)

	// 版本变化 + 探针到期：探针发现 ETag 变化，整资源
	// 作废并冷下载新版。
	newContent := bytes.Repeat([]byte{0xAB}, len(content))
	media.mu.Lock()
	media.etag, media.content = `"v2"`, newContent
	media.mu.Unlock()
	cache := downloader.playbackCache()
	key, _ := playbackCacheKey(upstream.URL + "/movie.mp4")
	cache.mu.Lock()
	delete(cache.probed, key)
	cache.mu.Unlock()

	entry, token = stream.nativeOpen("", ProviderMedia{URL: upstream.URL + "/movie.mp4?x-signature=three"})
	body = playbackGetRange(t, entry, "bytes=0-99")
	if !bytes.Equal(body, newContent[:100]) {
		t.Fatal("version-changed body should be new content")
	}
	stream.nativeRelease(token)
}

func TestPlaybackDiskCacheSegmentImportAndCrossSessionHit(t *testing.T) {
	var mu sync.Mutex
	hits := map[string]int{}
	upstream := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		mu.Lock()
		hits[request.URL.Path]++
		mu.Unlock()
		if request.URL.Path == "/index.m3u8" {
			writer.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
			_, _ = io.WriteString(writer, "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\nseg0.ts?x-signature=one\n#EXTINF:4,\nseg1.ts?x-signature=one\n#EXT-X-ENDLIST\n")
			return
		}
		body := bytes.Repeat([]byte(request.URL.Path[4]), 8192)
		writer.Header().Set("Content-Type", "video/MP2T")
		writer.Header().Set("ETag", `"`+request.URL.Path+`"`)
		http.ServeContent(writer, request, "seg.ts", time.Time{}, bytes.NewReader(body))
	}))
	t.Cleanup(upstream.Close)
	hitCount := func(path string) int {
		mu.Lock()
		defer mu.Unlock()
		return hits[path]
	}

	stream, downloader := playbackTestStream(t, t.TempDir())
	playFirstSegment := func() []byte {
		entry, token := stream.nativeOpen("", ProviderMedia{URL: upstream.URL + "/index.m3u8"})
		defer stream.nativeRelease(token)
		playlist := playbackGetRange(t, entry, "")
		for _, line := range strings.Split(string(playlist), "\n") {
			if strings.HasPrefix(line, "http://127.0.0.1") {
				body := playbackGetRange(t, line, "")
				// 等会话缓存下载完成并回填磁盘再释放会话。
				waitPlaybackChunk(t, downloader, upstream.URL+"/seg0.ts", 0)
				return body
			}
		}
		t.Fatal("no segment URL in playlist")
		return nil
	}

	// 第一遍：会话缓存下载 seg0 并回填磁盘。
	body := playFirstSegment()
	if len(body) != 8192 || body[0] != '0' {
		t.Fatalf("seg0 body len=%d first=%q", len(body), body[:1])
	}
	if got := hitCount("/seg0.ts"); got != 1 {
		t.Fatalf("seg0 upstream hits = %d, want 1", got)
	}

	// 第二遍（新会话）：磁盘完整命中，seg0 不再打上游。
	body = playFirstSegment()
	if len(body) != 8192 || body[0] != '0' {
		t.Fatalf("seg0 second body len=%d first=%q", len(body), body[:1])
	}
	if got := hitCount("/seg0.ts"); got != 1 {
		t.Fatalf("seg0 upstream hits after cross-session = %d, want 1", got)
	}
}

func TestPlaybackDiskCacheBypassIncognitoAndCredentials(t *testing.T) {
	stream, downloader := playbackTestStream(t, t.TempDir())
	request, _ := http.NewRequest(http.MethodGet, "http://127.0.0.1/x", nil)
	asset := nativeStreamAsset{kind: "media", address: "https://cdn.example.com/movie.mp4"}

	session := &nativeStreamSession{source: "hongguo"}
	if !stream.playbackCacheEligible(request, session, asset) {
		t.Fatal("plain media should be eligible")
	}
	session.credentials = &MediaCredentials{Cookie: "sid=1"}
	if stream.playbackCacheEligible(request, session, asset) {
		t.Fatal("credentialed session should bypass")
	}
	session.credentials = nil
	downloader.setIncognitoMode("all")
	if stream.playbackCacheEligible(request, session, asset) {
		t.Fatal("incognito should bypass")
	}
	downloader.setIncognitoMode("off")

	segment := nativeStreamAsset{kind: "segment", address: "https://cdn.example.com/seg0.ts"}
	if stream.playbackCacheEligible(request, session, segment) {
		t.Fatal("live segment should bypass")
	}
	segment.vod = true
	if !stream.playbackCacheEligible(request, session, segment) {
		t.Fatal("vod segment should be eligible")
	}
	head, _ := http.NewRequest(http.MethodHead, "http://127.0.0.1/x", nil)
	if stream.playbackCacheEligible(head, session, asset) {
		t.Fatal("HEAD should bypass")
	}
	multi, _ := http.NewRequest(http.MethodGet, "http://127.0.0.1/x", nil)
	multi.Header.Set("Range", "bytes=0-1,4-5")
	if stream.playbackCacheEligible(multi, session, asset) {
		t.Fatal("multi-range should bypass")
	}
}

func TestPlaybackDiskCacheLRUEvictionAndCRC(t *testing.T) {
	dir := t.TempDir()
	cache := newPlaybackDiskCache(dir)
	now := time.Now()
	put := func(key string, chunks int, access time.Time) {
		meta := &playbackCacheMeta{
			Version: playbackCacheMetaVersion, ETag: `"e"`,
			Total: int64(chunks) << 20, Chunks: map[int64]playbackCacheChunkMeta{},
			CreatedAt: access, ProbedAt: access, LastAccess: access,
		}
		cache.putMeta(key, meta)
		for index := 0; index < chunks; index++ {
			cache.storeChunk(key, int64(index), make([]byte, playbackCacheChunkBytes), 1<<40)
		}
		cache.mu.Lock()
		cache.metas[key].LastAccess = access
		cache.mu.Unlock()
	}
	put("old", 2, now.Add(-time.Hour))
	put("mid", 2, now.Add(-time.Minute))
	put("new", 2, now)

	// 容量 4MiB：淘汰最旧的 old，保留 mid/new。
	cache.evict(4<<20, "")
	if cache.loadMeta("old") != nil {
		t.Fatal("oldest resource should be evicted")
	}
	if cache.loadMeta("mid") == nil || cache.loadMeta("new") == nil {
		t.Fatal("newer resources should stay")
	}
	if _, err := os.Stat(filepath.Join(dir, "old")); !os.IsNotExist(err) {
		t.Fatal("evicted resource dir should be removed")
	}

	// CRC 损坏：readChunk 当 miss 并摘掉登记。
	meta := cache.loadMeta("new")
	chunkFile := cache.chunkPath("new", 0)
	if err := os.WriteFile(chunkFile, bytes.Repeat([]byte{1}, playbackCacheChunkBytes), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, hit := cache.readChunk("new", meta, 0); hit {
		t.Fatal("corrupted chunk should miss")
	}
	if _, found := cache.loadMeta("new").Chunks[0]; found {
		t.Fatal("corrupted chunk registration should be dropped")
	}
}
