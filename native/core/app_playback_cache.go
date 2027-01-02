package core

// 跨会话视频磁盘缓存：与会话级 HLS 分片缓存
// （app_stream_cache.go，退出播放即删）互补，这里把
// 点播媒体（MP4 等单文件）与 VOD HLS 分片按 1MiB
// 分段落盘到缓存目录 playback-cache/，重启/重播时
// Range 命中直接读盘，缺口才向上游补齐。只缓存
// GET 单 Range、带强 ETag 且总长已知的响应；无痕、
// 带凭据（Cookie/鉴权头/媒体授权器）、no-store/
// private/Set-Cookie 一律绕过。命中前按版本探针
// （If-Range 强 ETag）校验源文件未变，变了整资源
// 作废重下。容量由设置 PlaybackCacheMiB 控制
// （默认 512MiB，0 关闭），超限按资源 LRU 淘汰。
// HLS 分片不自己下载：会话缓存下载完成后回填到
// 这里（importPlaybackCacheSegment），下次播放完整
// 命中直接读盘跳过会话缓存，避免双下载；直播分片
// （无 ENDLIST）不进磁盘缓存。

import (
	"bufio"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"hash/crc32"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	playbackCacheChunkBytes    = 1 << 20
	playbackCacheMaxSpanChunks = 16
	playbackCacheMetaVersion   = 1
)

// playbackCacheProbeInterval 是版本探针间隔：本进程内
// 首次命中必探，之后超过该间隔再命中才复探；间隔内
// 直接读盘。包级变量方便测试调整。
var playbackCacheProbeInterval = 30 * time.Minute

var playbackCacheCRCTable = crc32.MakeTable(crc32.Castagnoli)

var errPlaybackCacheVersionChanged = errors.New("播放缓存源文件已变化")

// playbackCacheSignatureParams 是缓存 key 里要剥离的
// 签名类 query 参数：红果 lk3s/x-expires/x-signature
// 每次解析都轮换，不剥离则同一视频永远 miss。其余
// 参数保留，仍参与 key 区分不同内容。
var playbackCacheSignatureParams = map[string]bool{
	"lk3s": true, "x-expires": true, "x-signature": true,
	"expires": true, "signature": true, "sign": true,
	"auth_key": true, "authkey": true, "token": true,
	"access_token": true, "key-pair-id": true, "policy": true,
	"wssecret": true, "wstime": true,
	"q-sign-algorithm": true, "q-ak": true, "q-sign-time": true,
	"q-key-time": true, "q-header-list": true,
	"q-url-param-list": true, "q-signature": true,
}

func playbackCacheSignatureParam(name string) bool {
	name = strings.ToLower(name)
	if playbackCacheSignatureParams[name] {
		return true
	}
	for _, prefix := range []string{"x-amz-", "x-goog-", "x-oss-"} {
		if strings.HasPrefix(name, prefix) {
			return true
		}
	}
	return false
}

// playbackCacheKey 由媒体地址生成磁盘缓存 key：剥离
// 签名参数、统一 scheme/host 大小写与默认端口后哈希。
// 带 userinfo 或非 http(s) 的地址不可缓存。
func playbackCacheKey(address string) (string, bool) {
	parsed, err := url.Parse(address)
	if err != nil || parsed.Host == "" || parsed.User != nil {
		return "", false
	}
	parsed.Scheme = strings.ToLower(parsed.Scheme)
	if parsed.Scheme != "http" && parsed.Scheme != "https" {
		return "", false
	}
	host := strings.ToLower(parsed.Hostname())
	if port := parsed.Port(); port != "" &&
		!((parsed.Scheme == "https" && port == "443") ||
			(parsed.Scheme == "http" && port == "80")) {
		host += ":" + port
	}
	parsed.Host = host
	query := parsed.Query()
	for name := range query {
		if playbackCacheSignatureParam(name) {
			delete(query, name)
		}
	}
	parsed.RawQuery = query.Encode()
	parsed.Fragment = ""
	digest := sha256.Sum256([]byte(parsed.String()))
	return hex.EncodeToString(digest[:]), true
}

func strongETag(value string) bool {
	value = strings.TrimSpace(value)
	return len(value) >= 2 && value[0] == '"' && value[len(value)-1] == '"'
}

// playbackCacheResponseCacheable 判断响应头是否允许落盘：
// Set-Cookie、no-store/no-cache/private、Vary 带
// Cookie/Authorization/* 的都不存。
func playbackCacheResponseCacheable(header http.Header) bool {
	if header.Get("Set-Cookie") != "" {
		return false
	}
	for _, value := range header.Values("Cache-Control") {
		for _, token := range strings.Split(value, ",") {
			switch strings.ToLower(strings.TrimSpace(token)) {
			case "no-store", "no-cache", "private":
				return false
			}
		}
	}
	for _, value := range header.Values("Vary") {
		for _, token := range strings.Split(value, ",") {
			switch strings.ToLower(strings.TrimSpace(token)) {
			case "*", "cookie", "authorization":
				return false
			}
		}
	}
	return true
}

type playbackCacheChunkMeta struct {
	Length int64  `json:"length"`
	CRC    uint32 `json:"crc"`
}

type playbackCacheMeta struct {
	Version     int                             `json:"version"`
	ETag        string                          `json:"etag"`
	Total       int64                           `json:"total"`
	ContentType string                          `json:"contentType,omitempty"`
	Modified    string                          `json:"modified,omitempty"`
	Chunks      map[int64]playbackCacheChunkMeta `json:"chunks"`
	CreatedAt   time.Time                       `json:"createdAt"`
	ProbedAt    time.Time                       `json:"probedAt"`
	LastAccess  time.Time                       `json:"lastAccess"`

	bytes int64 // 已落盘字节合计，由 Chunks 推导，不持久化
}

func (meta *playbackCacheMeta) clone() *playbackCacheMeta {
	if meta == nil {
		return nil
	}
	copied := *meta
	copied.Chunks = make(map[int64]playbackCacheChunkMeta, len(meta.Chunks))
	for index, chunk := range meta.Chunks {
		copied.Chunks[index] = chunk
	}
	return &copied
}

func (meta *playbackCacheMeta) recount() {
	meta.bytes = 0
	for _, chunk := range meta.Chunks {
		meta.bytes += chunk.Length
	}
}

// complete 表示全部 chunk 都已落盘（HLS 分片完整命中
// 才跳过会话缓存时用；媒体 Range 允许部分命中）。
func (meta *playbackCacheMeta) complete() bool {
	if meta == nil || meta.Total <= 0 {
		return false
	}
	return int64(len(meta.Chunks)) >= (meta.Total+playbackCacheChunkBytes-1)/playbackCacheChunkBytes
}

func playbackCacheChunkLength(total, index int64) int64 {
	start := index * playbackCacheChunkBytes
	if start >= total {
		return 0
	}
	return min(int64(playbackCacheChunkBytes), total-start)
}

type playbackDiskCache struct {
	dir string

	mu      sync.Mutex
	metas   map[string]*playbackCacheMeta
	claims  map[string]chan struct{}
	probed  map[string]bool
	active  map[string]int
	scanned bool
}

func newPlaybackDiskCache(dir string) *playbackDiskCache {
	return &playbackDiskCache{
		dir: dir, metas: map[string]*playbackCacheMeta{},
		claims: map[string]chan struct{}{}, probed: map[string]bool{},
		active: map[string]int{},
	}
}

// playbackCacheCapacityBytes 返回当前容量上限；设置未
// 应用时（裸 Downloader/测试）按默认 512MiB。
func (d *Downloader) playbackCacheCapacityBytes() int64 {
	if d == nil {
		return 0
	}
	if stored := d.playbackCacheMiB.Load(); stored > 0 {
		return (stored - 1) << 20
	}
	return 512 << 20
}

// setPlaybackCacheMiB 应用设置里的容量：0 关闭并清掉
// 已有缓存，调小则立即按 LRU 淘汰到上限内。
func (d *Downloader) setPlaybackCacheMiB(mib int) {
	if d == nil {
		return
	}
	if mib < 0 {
		mib = 0
	}
	d.playbackCacheMiB.Store(int64(mib) + 1)
	if mib == 0 && d.cfg.cacheDir != "" {
		// 关闭即清掉已有磁盘缓存（真实缓存目录才清，
		// 临时目录兜底不碰其他实例的文件）。
		d.playbackCache().evict(0, "")
	} else if cache := d.existingPlaybackCache(); cache != nil {
		cache.evict(d.playbackCacheCapacityBytes(), "")
	}
}

func (d *Downloader) existingPlaybackCache() *playbackDiskCache {
	if d == nil {
		return nil
	}
	d.playbackCacheMu.Lock()
	defer d.playbackCacheMu.Unlock()
	return d.playbackCacheStore
}

// playbackCache 懒创建磁盘缓存：优先应用缓存目录
// （清缓存会一并清掉，索引靠 CRC/文件缺失自愈），
// 未配置时退到系统临时目录，与会话缓存一致。
func (d *Downloader) playbackCache() *playbackDiskCache {
	d.playbackCacheMu.Lock()
	defer d.playbackCacheMu.Unlock()
	if d.playbackCacheStore == nil {
		dir := filepath.Join(os.TempDir(), "yingguo-playback-cache")
		if d.cfg.cacheDir != "" {
			dir = filepath.Join(d.cfg.cacheDir, "playback-cache")
		}
		d.playbackCacheStore = newPlaybackDiskCache(dir)
	}
	return d.playbackCacheStore
}

func (cache *playbackDiskCache) resourceDir(key string) string {
	return filepath.Join(cache.dir, key)
}

func (cache *playbackDiskCache) chunkPath(key string, index int64) string {
	return filepath.Join(cache.resourceDir(key), strconv.FormatInt(index, 10)+".chunk")
}

// loadMeta 返回 meta 快照（内存优先，miss 时读盘）。
// 无效 meta（弱 ETag/总长缺失/版本不符）视为不存在。
func (cache *playbackDiskCache) loadMeta(key string) *playbackCacheMeta {
	cache.mu.Lock()
	defer cache.mu.Unlock()
	if meta := cache.metas[key]; meta != nil {
		return meta.clone()
	}
	meta := cache.readMetaLocked(key)
	if meta == nil {
		return nil
	}
	cache.metas[key] = meta
	return meta.clone()
}

func (cache *playbackDiskCache) readMetaLocked(key string) *playbackCacheMeta {
	data, err := os.ReadFile(filepath.Join(cache.resourceDir(key), "meta.json"))
	if err != nil || len(data) > 4<<20 {
		return nil
	}
	var meta playbackCacheMeta
	if json.Unmarshal(data, &meta) != nil || meta.Version != playbackCacheMetaVersion ||
		!strongETag(meta.ETag) || meta.Total <= 0 {
		return nil
	}
	if meta.Chunks == nil {
		meta.Chunks = map[int64]playbackCacheChunkMeta{}
	}
	for index, chunk := range meta.Chunks {
		if chunk.Length != playbackCacheChunkLength(meta.Total, index) {
			delete(meta.Chunks, index)
		}
	}
	meta.recount()
	return &meta
}

// scanLocked 把盘上已有资源全部读进索引，供容量淘汰
// 记账；只扫一次，之后靠内存索引维护。
func (cache *playbackDiskCache) scanLocked() {
	if cache.scanned {
		return
	}
	cache.scanned = true
	entries, err := os.ReadDir(cache.dir)
	if err != nil {
		return
	}
	for _, entry := range entries {
		if !entry.IsDir() || cache.metas[entry.Name()] != nil {
			continue
		}
		if meta := cache.readMetaLocked(entry.Name()); meta != nil {
			cache.metas[entry.Name()] = meta
		}
	}
}

func (cache *playbackDiskCache) persistLocked(key string, meta *playbackCacheMeta) {
	dir := cache.resourceDir(key)
	if os.MkdirAll(dir, 0o700) != nil {
		return
	}
	data, err := json.Marshal(meta)
	if err != nil {
		return
	}
	temp, err := os.CreateTemp(dir, "meta-*.tmp")
	if err != nil {
		return
	}
	name := temp.Name()
	if _, err := temp.Write(data); err != nil {
		_ = temp.Close()
		_ = os.Remove(name)
		return
	}
	if err := temp.Close(); err != nil {
		_ = os.Remove(name)
		return
	}
	_ = os.Rename(name, filepath.Join(dir, "meta.json"))
}

// putMeta 登记新 meta（冷下载/分片回填时），并标记本
// 进程已探活（刚从上游拿到，不必再探）。
func (cache *playbackDiskCache) putMeta(key string, meta *playbackCacheMeta) {
	cache.mu.Lock()
	defer cache.mu.Unlock()
	meta.recount()
	cache.metas[key] = meta.clone()
	cache.probed[key] = true
	cache.persistLocked(key, meta)
}

func (cache *playbackDiskCache) touch(key string) {
	cache.mu.Lock()
	if meta := cache.metas[key]; meta != nil {
		meta.LastAccess = time.Now()
	}
	cache.mu.Unlock()
}

func (cache *playbackDiskCache) probeNeeded(key string, meta *playbackCacheMeta) bool {
	cache.mu.Lock()
	defer cache.mu.Unlock()
	return !cache.probed[key] || time.Since(meta.ProbedAt) > playbackCacheProbeInterval
}

func (cache *playbackDiskCache) markProbed(key string) {
	cache.mu.Lock()
	defer cache.mu.Unlock()
	cache.probed[key] = true
	if meta := cache.metas[key]; meta != nil {
		meta.ProbedAt = time.Now()
		meta.LastAccess = time.Now()
		cache.persistLocked(key, meta)
	}
}

// purge 整资源作废（版本变化/响应变 private/容量调小
// 到装不下单个资源时）。
func (cache *playbackDiskCache) purge(key string) {
	cache.mu.Lock()
	delete(cache.metas, key)
	delete(cache.probed, key)
	_ = os.RemoveAll(cache.resourceDir(key))
	cache.mu.Unlock()
}

func (cache *playbackDiskCache) markActive(key string) {
	cache.mu.Lock()
	cache.active[key]++
	cache.mu.Unlock()
}

func (cache *playbackDiskCache) unmarkActive(key string) {
	cache.mu.Lock()
	if cache.active[key] <= 1 {
		delete(cache.active, key)
	} else {
		cache.active[key]--
	}
	cache.mu.Unlock()
}

// claim 抢占某个 chunk（index=-1 为整资源冷下载占位）
// 的下载权，防止同一 chunk 并发双下载；抢不到返回
// 等待通道，持有者 releaseClaim 时关闭。
func (cache *playbackDiskCache) claim(key string, index int64) (chan struct{}, bool) {
	id := key + "/" + strconv.FormatInt(index, 10)
	cache.mu.Lock()
	defer cache.mu.Unlock()
	if pending := cache.claims[id]; pending != nil {
		return pending, false
	}
	pending := make(chan struct{})
	cache.claims[id] = pending
	return pending, true
}

func (cache *playbackDiskCache) releaseClaim(key string, index int64) {
	id := key + "/" + strconv.FormatInt(index, 10)
	cache.mu.Lock()
	if pending := cache.claims[id]; pending != nil {
		delete(cache.claims, id)
		close(pending)
	}
	cache.mu.Unlock()
}

// evict 超容量时按资源 LastAccess 从旧到新淘汰，跳过
// 正在播放/回填的资源与 keepKey（刚写入的资源）。
func (cache *playbackDiskCache) evict(capacity int64, keepKey string) {
	cache.mu.Lock()
	defer cache.mu.Unlock()
	cache.scanLocked()
	var total int64
	type candidate struct {
		key        string
		bytes      int64
		lastAccess time.Time
	}
	candidates := []candidate{}
	for key, meta := range cache.metas {
		total += meta.bytes
		if key != keepKey && cache.active[key] == 0 {
			candidates = append(candidates, candidate{key, meta.bytes, meta.LastAccess})
		}
	}
	if total <= capacity {
		return
	}
	sort.Slice(candidates, func(i, j int) bool {
		return candidates[i].lastAccess.Before(candidates[j].lastAccess)
	})
	for _, item := range candidates {
		if total <= capacity {
			break
		}
		delete(cache.metas, item.key)
		delete(cache.probed, item.key)
		_ = os.RemoveAll(cache.resourceDir(item.key))
		total -= item.bytes
	}
}

// readChunk 读一个 chunk 并校验长度与 CRC；文件缺失
// （清缓存）或校验失败都当 miss 并摘掉登记，调用方
// 走缺口补齐重新下载。
func (cache *playbackDiskCache) readChunk(key string, meta *playbackCacheMeta, index int64) ([]byte, bool) {
	chunk, found := meta.Chunks[index]
	if !found || chunk.Length != playbackCacheChunkLength(meta.Total, index) {
		return nil, false
	}
	data, err := os.ReadFile(cache.chunkPath(key, index))
	if err != nil || int64(len(data)) != chunk.Length ||
		crc32.Checksum(data, playbackCacheCRCTable) != chunk.CRC {
		cache.dropChunk(key, index)
		return nil, false
	}
	return data, true
}

func (cache *playbackDiskCache) dropChunk(key string, index int64) {
	cache.mu.Lock()
	if meta := cache.metas[key]; meta != nil {
		if _, found := meta.Chunks[index]; found {
			delete(meta.Chunks, index)
			meta.recount()
			cache.persistLocked(key, meta)
		}
	}
	cache.mu.Unlock()
	_ = os.Remove(cache.chunkPath(key, index))
}

// storeChunk 把完整 chunk 原子落盘并登记到 meta，
// 随后做容量淘汰。容量为 0 或 meta 已作废时不存。
func (cache *playbackDiskCache) storeChunk(key string, index int64, data []byte, capacity int64) {
	if capacity <= 0 || len(data) == 0 {
		return
	}
	dir := cache.resourceDir(key)
	if os.MkdirAll(dir, 0o700) != nil {
		return
	}
	temp, err := os.CreateTemp(dir, "chunk-*.tmp")
	if err != nil {
		return
	}
	name := temp.Name()
	if _, err := temp.Write(data); err != nil {
		_ = temp.Close()
		_ = os.Remove(name)
		return
	}
	if err := temp.Close(); err != nil {
		_ = os.Remove(name)
		return
	}
	if err := os.Rename(name, cache.chunkPath(key, index)); err != nil {
		_ = os.Remove(name)
		return
	}
	cache.mu.Lock()
	meta := cache.metas[key]
	if meta == nil || int64(len(data)) != playbackCacheChunkLength(meta.Total, index) {
		cache.mu.Unlock()
		_ = os.Remove(cache.chunkPath(key, index))
		return
	}
	meta.Chunks[index] = playbackCacheChunkMeta{
		Length: int64(len(data)),
		CRC:    crc32.Checksum(data, playbackCacheCRCTable),
	}
	meta.LastAccess = time.Now()
	meta.recount()
	cache.persistLocked(key, meta)
	cache.mu.Unlock()
	cache.evict(capacity, key)
}

// playbackCacheEligible 是请求级绕过判断：仅 GET 单
// Range、媒体或 VOD 分片/初始化段；无痕、带凭据、
// 媒体授权器注入鉴权头的都不进磁盘缓存。
func (stream *nativeStreamServer) playbackCacheEligible(request *http.Request, session *nativeStreamSession, asset nativeStreamAsset) bool {
	if request.Method != http.MethodGet || asset.localFile != "" {
		return false
	}
	switch asset.kind {
	case "media":
	case "segment", "map":
		if !asset.vod {
			return false
		}
	default:
		return false
	}
	if strings.Contains(request.Header.Get("Range"), ",") {
		return false // 多段 Range 不缓存
	}
	if request.Header.Get("Cookie") != "" || request.Header.Get("Authorization") != "" {
		return false
	}
	if stream.downloader.isIncognito(session.source) {
		return false
	}
	if credentials := session.credentials; credentials != nil &&
		(credentials.Cookie != "" || len(credentials.Headers) > 0) {
		return false
	}
	if parsed, err := url.Parse(asset.address); err == nil &&
		stream.downloader.mediaAuthorizer(parsed) != nil {
		return false
	}
	return stream.downloader.playbackCacheCapacityBytes() > 0
}

// playbackCacheHasMeta 供会话缓存预取去重：磁盘已有
// 该分片 meta 时播放请求会走磁盘路径（含缺口补齐），
// 预取不必再经会话缓存下载一遍。
func (stream *nativeStreamServer) playbackCacheHasMeta(session *nativeStreamSession, asset nativeStreamAsset) bool {
	if !asset.vod || stream.downloader.playbackCacheCapacityBytes() <= 0 ||
		stream.downloader.isIncognito(session.source) {
		return false
	}
	if credentials := session.credentials; credentials != nil &&
		(credentials.Cookie != "" || len(credentials.Headers) > 0) {
		return false
	}
	key, ok := playbackCacheKey(asset.address)
	if !ok {
		return false
	}
	return stream.downloader.playbackCache().loadMeta(key) != nil
}

type playbackProbeOutcome int

const (
	playbackProbeOK playbackProbeOutcome = iota
	playbackProbeChanged
	playbackProbePlaylist
	playbackProbeUnreachable // 网络错误/签名过期等：继续用缓存，不更新探针时间（HTTP 有响应时更新）
)

// probePlaybackCache 版本探针：Range bytes=0-0 +
// If-Range 强 ETag。206 且总长/ETag 一致为未变；
// 200 且 ETag/总长不一致或 416 为已变；实际是播放
// 列表则整资源作废并回退原代理路径。
func (stream *nativeStreamServer) probePlaybackCache(ctx context.Context, session *nativeStreamSession, asset nativeStreamAsset, key string, meta *playbackCacheMeta) playbackProbeOutcome {
	cache := stream.downloader.playbackCache()
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, asset.address, nil)
	if err != nil {
		return playbackProbeUnreachable
	}
	request.Header.Set("User-Agent", UserAgent)
	request.Header.Set("Referer", session.referer)
	request.Header.Set("Range", "bytes=0-0")
	request.Header.Set("If-Range", meta.ETag)
	response, err := stream.nativeRequest(request)
	if err != nil {
		return playbackProbeUnreachable
	}
	defer response.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(response.Body, 64<<10))
	contentType := strings.ToLower(response.Header.Get("Content-Type"))
	finalURL := request.URL
	if response.Request != nil && response.Request.URL != nil {
		finalURL = response.Request.URL
	}
	if strings.Contains(contentType, "mpegurl") ||
		strings.HasSuffix(strings.ToLower(finalURL.Path), ".m3u8") {
		return playbackProbePlaylist
	}
	switch response.StatusCode {
	case http.StatusPartialContent:
		start, _, total, valid := nativeContentRange(response.Header.Get("Content-Range"))
		etag := response.Header.Get("ETag")
		if valid && start == 0 && total == meta.Total && (etag == "" || etag == meta.ETag) {
			cache.markProbed(key)
			return playbackProbeOK
		}
		return playbackProbeChanged
	case http.StatusOK:
		// 服务器忽略 Range 或 If-Range 不匹配返回全量：
		// ETag 与总长都一致才算未变。
		if response.Header.Get("ETag") == meta.ETag &&
			(response.ContentLength < 0 || response.ContentLength == meta.Total) {
			cache.markProbed(key)
			return playbackProbeOK
		}
		return playbackProbeChanged
	case http.StatusRequestedRangeNotSatisfiable:
		return playbackProbeChanged
	default:
		// 403/404/5xx：签名过期或源站抖动时缓存仍可用；
		// 记一次探针时间，避免每次播放都先打一发失败探针。
		cache.markProbed(key)
		return playbackProbeUnreachable
	}
}

// servePlaybackDiskCache 是 app_stream 代理路径的磁盘
// 缓存入口。返回 false 表示未接管，调用方走原路径
// （会话分片缓存或直连代理）；返回 true 表示已应答
// （含已发响应头后中途失败，播放器重试即可）。
func (stream *nativeStreamServer) servePlaybackDiskCache(ctx context.Context, writer http.ResponseWriter, request *http.Request, session *nativeStreamSession, asset nativeStreamAsset) bool {
	if !stream.playbackCacheEligible(request, session, asset) {
		return false
	}
	key, ok := playbackCacheKey(asset.address)
	if !ok {
		return false
	}
	cache := stream.downloader.playbackCache()
	capacity := stream.downloader.playbackCacheCapacityBytes()
	cache.markActive(key)
	defer cache.unmarkActive(key)

	for round := 0; round < 3; round++ {
		meta := cache.loadMeta(key)
		if meta != nil && meta.Total > capacity {
			cache.purge(key) // 容量调小到装不下单个资源
			meta = nil
		}
		if meta != nil {
			if cache.probeNeeded(key, meta) {
				switch stream.probePlaybackCache(ctx, session, asset, key, meta) {
				case playbackProbeChanged:
					cache.purge(key)
					continue
				case playbackProbePlaylist:
					cache.purge(key)
					return false
				}
			}
			return stream.servePlaybackCacheHit(ctx, writer, request, session, asset, key, meta)
		}
		if asset.kind != "media" {
			// 分片冷 miss 交给会话缓存下载，完成后回填
			// 磁盘（importPlaybackCacheSegment），不双下载。
			return false
		}
		wait, owner := cache.claim(key, -1)
		if !owner {
			select {
			case <-wait:
				continue
			case <-ctx.Done():
				return true
			}
		}
		release := sync.OnceFunc(func() { cache.releaseClaim(key, -1) })
		handled := stream.servePlaybackCacheCold(ctx, writer, request, session, asset, key, release)
		release()
		return handled
	}
	return false
}

func playbackCacheWriteHeaders(writer http.ResponseWriter, meta *playbackCacheMeta, asset nativeStreamAsset, start, end int64, ranged bool) {
	contentType := meta.ContentType
	if contentType == "" {
		contentType = asset.contentType
	}
	if contentType != "" {
		writer.Header().Set("Content-Type", contentType)
	}
	writer.Header().Set("Accept-Ranges", "bytes")
	writer.Header().Set("ETag", meta.ETag)
	if meta.Modified != "" {
		writer.Header().Set("Last-Modified", meta.Modified)
	}
	writer.Header().Set("Content-Length", strconv.FormatInt(end-start+1, 10))
	if ranged {
		writer.Header().Set("Content-Range",
			fmt.Sprintf("bytes %d-%d/%d", start, end, meta.Total))
		writer.WriteHeader(http.StatusPartialContent)
	} else {
		writer.WriteHeader(http.StatusOK)
	}
}

// servePlaybackCacheHit 应答已有 meta 的请求：命中
// chunk 读盘（CRC 校验），缺口向上游补齐并落盘。
func (stream *nativeStreamServer) servePlaybackCacheHit(ctx context.Context, writer http.ResponseWriter, request *http.Request, session *nativeStreamSession, asset nativeStreamAsset, key string, meta *playbackCacheMeta) bool {
	cache := stream.downloader.playbackCache()
	start, end, ranged, rangeOK := parseStreamRange(request.Header.Get("Range"), meta.Total)
	if !rangeOK {
		return false
	}
	if ifRange := request.Header.Get("If-Range"); ifRange != "" &&
		ifRange != meta.ETag && ifRange != meta.Modified {
		ranged, start, end = false, 0, meta.Total-1
	}
	if start >= meta.Total {
		writer.Header().Set("Content-Range", fmt.Sprintf("bytes */%d", meta.Total))
		writer.WriteHeader(http.StatusRequestedRangeNotSatisfiable)
		return true
	}
	if end < 0 || end >= meta.Total {
		end = meta.Total - 1
	}
	playbackCacheWriteHeaders(writer, meta, asset, start, end, ranged)
	cache.touch(key)

	pos := start
	for pos <= end {
		if ctx.Err() != nil {
			return true
		}
		fresh := cache.loadMeta(key)
		if fresh == nil || fresh.ETag != meta.ETag || fresh.Total != meta.Total {
			return true // 并发作废/换版：截断本次，播放器重试走新版
		}
		meta = fresh
		index := pos / playbackCacheChunkBytes
		chunkEnd := min(meta.Total-1, (index+1)*playbackCacheChunkBytes-1)
		if data, hit := cache.readChunk(key, meta, index); hit {
			sliceEnd := min(end, chunkEnd)
			part := data[pos-index*playbackCacheChunkBytes : sliceEnd-index*playbackCacheChunkBytes+1]
			if _, err := writer.Write(part); err != nil {
				return true
			}
			if flusher, ok := writer.(http.Flusher); ok {
				flusher.Flush()
			}
			pos = sliceEnd + 1
			continue
		}
		wait, owner := cache.claim(key, index)
		if !owner {
			select {
			case <-wait:
				continue
			case <-ctx.Done():
				return true
			}
		}
		// 连续缺口合并成一次上游 Range 请求（上限
		// playbackCacheMaxSpanChunks 个 chunk），逐个
		// 抢占 span 内 chunk 的下载权，抢不到就缩短。
		spanLast := index
		endIndex := end / playbackCacheChunkBytes
		for spanLast+1 <= endIndex && spanLast-index+1 < playbackCacheMaxSpanChunks {
			if _, found := meta.Chunks[spanLast+1]; found {
				break
			}
			spanLast++
		}
		claimed := []int64{index}
		for next := index + 1; next <= spanLast; next++ {
			if _, got := cache.claim(key, next); !got {
				spanLast = next - 1
				break
			}
			claimed = append(claimed, next)
		}
		spanStart := index * playbackCacheChunkBytes
		spanEnd := min(meta.Total-1, (spanLast+1)*playbackCacheChunkBytes-1)
		claimedSet := make(map[int64]bool, len(claimed))
		for _, claimedIndex := range claimed {
			claimedSet[claimedIndex] = true
		}
		err := stream.fetchPlaybackCacheSpan(ctx, writer, session, asset, key, meta,
			spanStart, spanEnd, pos, min(end, spanEnd), claimedSet)
		for _, claimedIndex := range claimed {
			cache.releaseClaim(key, claimedIndex)
		}
		if err != nil {
			return true // 响应头已发，截断让播放器重试
		}
		pos = min(end, spanEnd) + 1
	}
	return true
}

// fetchPlaybackCacheSpan 向上游补齐一段缺口：边喂播放器
// 边落盘完整 chunk。响应 ETag/总长与 meta 不符说明
// 源文件已变，整资源作废并报错（播放器重试后冷下载）。
func (stream *nativeStreamServer) fetchPlaybackCacheSpan(ctx context.Context, writer http.ResponseWriter, session *nativeStreamSession, asset nativeStreamAsset, key string, meta *playbackCacheMeta, spanStart, spanEnd, writeStart, writeEnd int64, preclaimed map[int64]bool) error {
	cache := stream.downloader.playbackCache()
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, asset.address, nil)
	if err != nil {
		return err
	}
	request.Header.Set("User-Agent", UserAgent)
	request.Header.Set("Referer", session.referer)
	request.Header.Set("Range", fmt.Sprintf("bytes=%d-%d", spanStart, spanEnd))
	request.Header.Set("If-Range", meta.ETag)
	response, err := stream.nativeRequest(request)
	if err != nil {
		return err
	}
	defer response.Body.Close()

	streamStart := spanStart
	switch response.StatusCode {
	case http.StatusPartialContent:
		start, _, total, valid := nativeContentRange(response.Header.Get("Content-Range"))
		etag := response.Header.Get("ETag")
		if !valid || start != spanStart || total != meta.Total ||
			(etag != "" && etag != meta.ETag) {
			cache.purge(key)
			return errPlaybackCacheVersionChanged
		}
	case http.StatusOK:
		// 忽略 Range 返回全量：版本一致才从头丢弃到缺口处。
		if response.Header.Get("ETag") != meta.ETag ||
			(response.ContentLength >= 0 && response.ContentLength != meta.Total) {
			cache.purge(key)
			return errPlaybackCacheVersionChanged
		}
		streamStart = 0
	default:
		return fmt.Errorf("媒体服务器返回 HTTP %d", response.StatusCode)
	}
	store := playbackCacheResponseCacheable(response.Header)
	if !store {
		cache.purge(key) // 响应转为不可缓存：已存的也一并作废
	}
	return stream.streamPlaybackCacheBody(ctx, writer, response.Body, key, meta,
		streamStart, writeStart, writeEnd, spanEnd, store, preclaimed)
}

// streamPlaybackCacheBody 把上游 body（起始偏移
// streamStart）中 [writeStart, writeEnd] 喂给播放器，
// 同时把完整覆盖的 chunk 落盘；读到 readEnd 为止
// （可超出 writeEnd 以补完最后一个 chunk）。播放器
// 断开或上游提前 EOF 都返回错误，已完成 chunk 保留。
func (stream *nativeStreamServer) streamPlaybackCacheBody(ctx context.Context, writer http.ResponseWriter, body io.Reader, key string, meta *playbackCacheMeta, streamStart, writeStart, writeEnd, readEnd int64, store bool, preclaimed map[int64]bool) error {
	cache := stream.downloader.playbackCache()
	capacity := stream.downloader.playbackCacheCapacityBytes()
	flusher, _ := writer.(http.Flusher)
	buf := getStreamCopyBuffer()
	defer putStreamCopyBuffer(buf)

	pos := streamStart
	var chunkBuf []byte
	var chunkIndex int64 = -1
	chunkClaimed := false
	releaseChunk := func() {
		if chunkClaimed && !preclaimed[chunkIndex] {
			cache.releaseClaim(key, chunkIndex)
		}
		chunkClaimed = false
	}
	defer releaseChunk()

	for pos <= readEnd {
		want := min(int64(len(buf)), readEnd-pos+1)
		n, readErr := body.Read(buf[:want])
		if n > 0 {
			segment := buf[:n]
			segStart, segEnd := pos, pos+int64(n)-1
			if store && meta != nil {
				// 按 chunk 切分累积，集齐整 chunk 才落盘；
				// 只存从 chunk 起点完整看到的 chunk。
				for offset := int64(0); offset < int64(n); {
					at := segStart + offset
					index := at / playbackCacheChunkBytes
					if index != chunkIndex {
						releaseChunk()
						chunkIndex = index
						chunkBuf = nil
						if at == index*playbackCacheChunkBytes {
							chunkBuf = make([]byte, 0, playbackCacheChunkLength(meta.Total, index))
							// 冷下载流与缺口补齐可能同时写同一
							// chunk：抢不到下载权就不存这一块。
							// 缺口路径已由调用方抢占的直接算持有。
							if preclaimed[index] {
								chunkClaimed = true
							} else {
								_, chunkClaimed = cache.claim(key, index)
							}
						}
					}
					take := min(int64(n)-offset, (index+1)*playbackCacheChunkBytes-at)
					if chunkBuf != nil {
						chunkBuf = append(chunkBuf, segment[offset:offset+take]...)
						if int64(len(chunkBuf)) == playbackCacheChunkLength(meta.Total, index) {
							if chunkClaimed {
								cache.storeChunk(key, index, chunkBuf, capacity)
							}
							chunkBuf = nil
							releaseChunk()
						}
					}
					offset += take
				}
			}
			if segEnd >= writeStart && segStart <= writeEnd {
				from := max(segStart, writeStart) - segStart
				to := min(segEnd, writeEnd) - segStart + 1
				if _, err := writer.Write(segment[from:to]); err != nil {
					return err
				}
				if flusher != nil {
					flusher.Flush()
				}
			}
			pos += int64(n)
		}
		if readErr != nil {
			if errors.Is(readErr, io.EOF) && pos > writeEnd {
				return nil
			}
			if errors.Is(readErr, io.EOF) {
				return io.ErrUnexpectedEOF
			}
			return readErr
		}
		if ctx.Err() != nil {
			return ctx.Err()
		}
	}
	return nil
}

// servePlaybackCacheCold 处理媒体冷 miss：先向上游发
// Range 请求（起点向下对齐 chunk），确认强 ETag +
// 总长 + 可缓存后登记 meta，再边喂播放器边落盘。
// 不可缓存的响应直接透传（与直连代理等价）；实际是
// 播放列表则返回 false 回退原路径改写。release 在
// meta 登记后提前释放冷下载占位，让并发请求转入
// 命中/缺口路径而不是等整段流完。
func (stream *nativeStreamServer) servePlaybackCacheCold(ctx context.Context, writer http.ResponseWriter, request *http.Request, session *nativeStreamSession, asset nativeStreamAsset, key string, release func()) bool {
	cache := stream.downloader.playbackCache()
	capacity := stream.downloader.playbackCacheCapacityBytes()
	start, end, ranged, rangeOK := parseStreamRange(request.Header.Get("Range"), -1)
	if !rangeOK {
		return false // suffix/多段等无总长解析不了的回退直连
	}
	fetchStart := start - start%playbackCacheChunkBytes
	rangeHeader := fmt.Sprintf("bytes=%d-", fetchStart)
	if end >= 0 {
		fetchEnd := end + (playbackCacheChunkBytes - 1 - end%playbackCacheChunkBytes)
		rangeHeader = fmt.Sprintf("bytes=%d-%d", fetchStart, fetchEnd)
	}
	upstream, err := http.NewRequestWithContext(ctx, http.MethodGet, asset.address, nil)
	if err != nil {
		http.Error(writer, "媒体地址无效", http.StatusBadGateway)
		return true
	}
	upstream.Header.Set("User-Agent", UserAgent)
	upstream.Header.Set("Referer", session.referer)
	upstream.Header.Set("Range", rangeHeader)
	response, err := stream.nativeRequest(upstream)
	if err != nil {
		http.Error(writer, "读取媒体失败，请重试", http.StatusBadGateway)
		return true
	}
	defer response.Body.Close()

	if response.StatusCode == http.StatusRequestedRangeNotSatisfiable {
		if value := response.Header.Get("Content-Range"); value != "" {
			writer.Header().Set("Content-Range", value)
		}
		writer.WriteHeader(http.StatusRequestedRangeNotSatisfiable)
		return true
	}
	if response.StatusCode != http.StatusOK && response.StatusCode != http.StatusPartialContent {
		body, _ := io.ReadAll(io.LimitReader(response.Body, 64<<10))
		err := stream.downloader.catalogResponseError(upstream, response, body)
		http.Error(writer, err.Error(), response.StatusCode)
		return true
	}

	contentType := response.Header.Get("Content-Type")
	finalURL := upstream.URL
	if response.Request != nil && response.Request.URL != nil {
		finalURL = response.Request.URL
	}
	reader := bufio.NewReader(response.Body)
	peek, _ := reader.Peek(512)
	head := strings.TrimSpace(strings.TrimPrefix(string(peek), "\ufeff"))
	if strings.Contains(strings.ToLower(contentType), "mpegurl") ||
		strings.HasSuffix(strings.ToLower(finalURL.Path), ".m3u8") ||
		strings.HasPrefix(head, "#EXTM3U") {
		return false // 实际是播放列表，回退原路径改写
	}

	streamStart := int64(0)
	total := response.ContentLength
	if response.StatusCode == http.StatusPartialContent {
		rangeStart, _, rangeTotal, valid := nativeContentRange(response.Header.Get("Content-Range"))
		if !valid || rangeStart != fetchStart {
			// Range 应答对不上：不缓存也不透传错位数据，
			// 回退直连重新请求。
			return false
		}
		streamStart, total = rangeStart, rangeTotal
	}
	etag := response.Header.Get("ETag")
	cacheable := strongETag(etag) && total > 0 && total <= capacity &&
		playbackCacheResponseCacheable(response.Header)

	if total > 0 && start >= total {
		writer.Header().Set("Content-Range", fmt.Sprintf("bytes */%d", total))
		writer.WriteHeader(http.StatusRequestedRangeNotSatisfiable)
		return true
	}
	writeEnd := end
	if total > 0 && (writeEnd < 0 || writeEnd >= total) {
		writeEnd = total - 1
	}

	var meta *playbackCacheMeta
	if cacheable {
		now := time.Now()
		meta = &playbackCacheMeta{
			Version: playbackCacheMetaVersion, ETag: etag, Total: total,
			ContentType: contentType, Modified: response.Header.Get("Last-Modified"),
			Chunks: map[int64]playbackCacheChunkMeta{},
			CreatedAt: now, ProbedAt: now, LastAccess: now,
		}
		cache.putMeta(key, meta)
		release()
	}

	if meta != nil {
		playbackCacheWriteHeaders(writer, meta, asset, start, writeEnd, ranged)
	} else {
		for _, name := range []string{"Content-Type", "Accept-Ranges", "ETag", "Last-Modified"} {
			if value := response.Header.Get(name); value != "" {
				writer.Header().Set(name, value)
			}
		}
		if total > 0 {
			writer.Header().Set("Content-Length", strconv.FormatInt(writeEnd-start+1, 10))
			if ranged {
				writer.Header().Set("Content-Range",
					fmt.Sprintf("bytes %d-%d/%d", start, writeEnd, total))
			}
		} else if ranged && writeEnd >= start {
			writer.Header().Set("Content-Length", strconv.FormatInt(writeEnd-start+1, 10))
			writer.Header().Set("Content-Range",
				fmt.Sprintf("bytes %d-%d/*", start, writeEnd))
		} else if ranged {
			// 开区间 Range 且总长未知（chunked）：writeEnd=-1，
			// 不能写负 Content-Length / bytes N--1/*，只报起点。
			writer.Header().Set("Content-Range",
				fmt.Sprintf("bytes %d-/*", start))
		}
		if ranged {
			writer.WriteHeader(http.StatusPartialContent)
		} else {
			writer.WriteHeader(http.StatusOK)
		}
	}

	readEnd := writeEnd
	if meta != nil {
		// 读到 writeEnd 所在 chunk 末尾，补完该 chunk 落盘。
		readEnd = min(total-1, (writeEnd/playbackCacheChunkBytes+1)*playbackCacheChunkBytes-1)
	}
	if total <= 0 {
		// 总长未知（chunked 全量）：透传到 EOF，不落盘。
		readEnd = int64(1) << 62
		writeEnd = readEnd
	}
	_ = stream.streamPlaybackCacheBody(ctx, writer, reader, key, meta,
		streamStart, start, writeEnd, readEnd, meta != nil, nil)
	return true
}

// importPlaybackCacheSegment 把会话缓存刚下完的 VOD
// 分片回填到磁盘缓存：同 ETag 已完整存在则跳过，
// 版本不同则整资源替换。条件不满足（直播/无痕/带
// 凭据/弱 ETag/响应不可缓存/超容量）静默不存。
func (stream *nativeStreamServer) importPlaybackCacheSegment(session *nativeStreamSession, entry *streamCacheEntry) {
	defer func() { _ = recover() }()
	asset := entry.asset
	if !asset.vod || (asset.kind != "segment" && asset.kind != "map") {
		return
	}
	capacity := stream.downloader.playbackCacheCapacityBytes()
	if capacity <= 0 || stream.downloader.isIncognito(session.source) {
		return
	}
	if credentials := session.credentials; credentials != nil &&
		(credentials.Cookie != "" || len(credentials.Headers) > 0) {
		return
	}
	entry.mu.Lock()
	etag, total, downloaded := entry.etag, entry.total, entry.downloaded
	contentType, modified, cacheable := entry.contentType, entry.modified, entry.diskCacheable
	entry.mu.Unlock()
	if !cacheable || !strongETag(etag) || total <= 0 || total != downloaded || total > capacity {
		return
	}
	if parsed, err := url.Parse(asset.address); err == nil &&
		stream.downloader.mediaAuthorizer(parsed) != nil {
		return
	}
	key, ok := playbackCacheKey(asset.address)
	if !ok {
		return
	}
	cache := stream.downloader.playbackCache()
	cache.markActive(key)
	defer cache.unmarkActive(key)
	if existing := cache.loadMeta(key); existing != nil {
		if existing.ETag == etag && existing.Total == total && existing.complete() {
			return
		}
		cache.purge(key)
	}
	file, err := os.Open(entry.path)
	if err != nil {
		file, err = os.Open(entry.partPath)
		if err != nil {
			return
		}
	}
	defer file.Close()
	now := time.Now()
	meta := &playbackCacheMeta{
		Version: playbackCacheMetaVersion, ETag: etag, Total: total,
		ContentType: contentType, Modified: modified,
		Chunks: map[int64]playbackCacheChunkMeta{},
		CreatedAt: now, ProbedAt: now, LastAccess: now,
	}
	cache.putMeta(key, meta)
	buf := make([]byte, playbackCacheChunkBytes)
	for index, offset := int64(0), int64(0); offset < total; index++ {
		want := playbackCacheChunkLength(total, index)
		if _, err := io.ReadFull(file, buf[:want]); err != nil {
			cache.purge(key)
			return
		}
		cache.storeChunk(key, index, buf[:want], capacity)
		offset += want
	}
	cache.evict(capacity, key)
}
