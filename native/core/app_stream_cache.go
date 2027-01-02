package core

// 播放边播边缓存：HLS 分片（及 EXT-X-MAP 初始化段）经本地代理时
// 落盘到缓存目录的会话子目录，播放器请求分片时边下载边 tail 喂
// 数据（不等整片下完），同时向前预取若干片，让源站抖动/慢速时
// 播放器仍有数十秒缓冲。分片下载断线自动 Range 续传重试；同一
// 分片只下载一次（seek 回看、播放器重试直接读缓存）。会话释放
// （退出播放器/投屏结束/闲置过期/容量淘汰）即删整个会话目录，
// 不占长期空间；单会话有容量上限，超限按最近最少使用淘汰已完成
// 分片（保护当前播放位置前方预取的片）。写盘失败/超大分片/
// 实际是播放列表等情况标记 bypass，自动回退原直连代理路径。

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

// 以下为包级变量而非常量，方便测试缩小容量/预取窗口。
var (
	// streamCacheMaxBytes 是单会话分片缓存容量上限。
	streamCacheMaxBytes int64 = 512 << 20
	// streamCacheSegmentMaxBytes 是单个分片可缓存上限，超过走直连。
	streamCacheSegmentMaxBytes int64 = 64 << 20
	// streamCachePrefetchAhead 是向前预取的分片数。
	streamCachePrefetchAhead = 6
	// streamCachePrefetchConcurrency 是预取并发数（播放器当前片
	// 不受此限，优先下载）。
	streamCachePrefetchConcurrency = 3
	// streamCacheFetchAttempts 是单个分片下载总尝试次数（含续传重试）。
	streamCacheFetchAttempts = 3
	// streamCacheRetryDelay 是分片下载重试退避基数，之后翻倍。
	streamCacheRetryDelay = 300 * time.Millisecond
)

type streamCacheEntry struct {
	id       string
	asset    nativeStreamAsset
	path     string // 完成后的文件
	partPath string // 下载中的文件

	mu           sync.Mutex
	notify       chan struct{} // 状态变化时关闭并重建，广播给等待者
	fetching     bool
	headersReady bool
	status       int
	contentType  string
	etag         string
	modified     string
	total        int64 // -1 未知
	downloaded   int64
	done         bool
	err          error
	bypass       bool
	// diskCacheable 表示上游响应头允许跨会话落盘
	// （无 Set-Cookie/no-store/private 等），完成时
	// 据此回填播放磁盘缓存。
	diskCacheable bool
	lastAccess    time.Time
}

func (entry *streamCacheEntry) signalLocked() {
	close(entry.notify)
	entry.notify = make(chan struct{})
}

type streamCacheSnapshot struct {
	notify       chan struct{}
	headersReady bool
	status       int
	contentType  string
	etag         string
	modified     string
	total        int64
	downloaded   int64
	done         bool
	err          error
	bypass       bool
}

func (entry *streamCacheEntry) snapshot() streamCacheSnapshot {
	entry.mu.Lock()
	defer entry.mu.Unlock()
	return streamCacheSnapshot{
		notify: entry.notify, headersReady: entry.headersReady, status: entry.status,
		contentType: entry.contentType, etag: entry.etag, modified: entry.modified,
		total: entry.total, downloaded: entry.downloaded, done: entry.done,
		err: entry.err, bypass: entry.bypass,
	}
}

type streamSegmentCache struct {
	dir string

	mu          sync.Mutex
	entries     map[string]*streamCacheEntry
	order       []string
	orderIndex  map[string]int
	lastIndex   int
	closed      bool
	prefetchSem chan struct{}
}

func newStreamSegmentCache(dir string) *streamSegmentCache {
	return &streamSegmentCache{
		dir: dir, entries: map[string]*streamCacheEntry{},
		orderIndex: map[string]int{}, lastIndex: -1,
		prefetchSem: make(chan struct{}, max(1, streamCachePrefetchConcurrency)),
	}
}

// streamCacheRoot 是分片缓存根目录：优先应用缓存目录（系统可
// 清理），未配置时退到系统临时目录。
func (stream *nativeStreamServer) streamCacheRoot() string {
	if stream.downloader != nil && stream.downloader.cfg.cacheDir != "" {
		return filepath.Join(stream.downloader.cfg.cacheDir, "stream-cache")
	}
	return filepath.Join(os.TempDir(), "yingguo-stream-cache")
}

// cleanupStreamCacheOrphans 删除上次运行遗留的会话缓存目录
// （正常退出播放器已删，这里兜底进程被杀的情况）。只删 1 小时
// 前的，避免误删其他引擎实例正在用的目录。
func (stream *nativeStreamServer) cleanupStreamCacheOrphans() {
	defer func() { _ = recover() }()
	root := stream.streamCacheRoot()
	entries, err := os.ReadDir(root)
	if err != nil {
		return
	}
	cutoff := time.Now().Add(-time.Hour)
	for _, entry := range entries {
		if info, err := entry.Info(); err == nil && info.ModTime().Before(cutoff) {
			_ = os.RemoveAll(filepath.Join(root, entry.Name()))
		}
	}
}

// ensureCache 懒创建会话分片缓存（纯 MP4 播放不建目录）。
func (session *nativeStreamSession) ensureCache(stream *nativeStreamServer) *streamSegmentCache {
	session.cacheMu.Lock()
	defer session.cacheMu.Unlock()
	if session.cache == nil {
		session.cache = newStreamSegmentCache(filepath.Join(stream.streamCacheRoot(), session.token))
	}
	return session.cache
}

func (session *nativeStreamSession) existingCache() *streamSegmentCache {
	session.cacheMu.Lock()
	defer session.cacheMu.Unlock()
	return session.cache
}

// closeCache 释放会话缓存：标记关闭并删除整个会话目录。预取
// goroutine 可能正与删目录竞态建文件，重试几次直到目录消失。
func (session *nativeStreamSession) closeCache() {
	cache := session.existingCache()
	if cache == nil {
		return
	}
	cache.mu.Lock()
	cache.closed = true
	cache.mu.Unlock()
	for attempt := 0; attempt < 20; attempt++ {
		if err := os.RemoveAll(cache.dir); err == nil {
			if _, statErr := os.Stat(cache.dir); os.IsNotExist(statErr) {
				return
			}
		}
		time.Sleep(10 * time.Millisecond)
	}
}

// noteOrder 记录播放列表里的分片顺序（直播列表刷新时追加新片），
// 返回是否首次、以及新追加分片的起始下标（-1 表示无追加）。
func (cache *streamSegmentCache) noteOrder(ids []string) (first bool, appendedFrom int) {
	cache.mu.Lock()
	defer cache.mu.Unlock()
	first = len(cache.order) == 0
	appendedFrom = -1
	for _, id := range ids {
		if _, seen := cache.orderIndex[id]; seen {
			continue
		}
		if appendedFrom < 0 {
			appendedFrom = len(cache.order)
		}
		cache.orderIndex[id] = len(cache.order)
		cache.order = append(cache.order, id)
	}
	// 直播/超长点播防 order 无限增长：只保留最近一段，丢弃的
	// 分片再被请求时只是失去预取定位，缓存本身不受影响。
	if len(cache.order) > 1024 {
		drop := len(cache.order) - 1024
		cache.order = append([]string{}, cache.order[drop:]...)
		cache.orderIndex = make(map[string]int, len(cache.order))
		for index, id := range cache.order {
			cache.orderIndex[id] = index
		}
		cache.lastIndex = max(-1, cache.lastIndex-drop)
		if appendedFrom >= 0 {
			appendedFrom = max(0, appendedFrom-drop)
		}
	}
	return first, appendedFrom
}

// notePlaylistOrder 播放列表改写后调用：记录分片顺序。首次拿到
// 媒体列表不立即预取（避免与既有 preload 抢带宽重复下载首片，
// 播放器请求首片时 noteSegmentServed 会触发向前预取）；直播
// 列表追加新片且播放位置接近新片时续上预取。
func (session *nativeStreamSession) notePlaylistOrder(stream *nativeStreamServer, ids []string) {
	if len(ids) == 0 {
		return
	}
	cache := session.ensureCache(stream)
	first, appendedFrom := cache.noteOrder(ids)
	if first {
		return
	}
	if appendedFrom >= 0 {
		cache.mu.Lock()
		lastIndex := cache.lastIndex
		cache.mu.Unlock()
		if lastIndex >= 0 && appendedFrom <= lastIndex+streamCachePrefetchAhead+1 {
			cache.prefetch(stream, session, lastIndex)
		}
	}
}

// noteSegmentServed 记录播放器正在播的分片并向前预取。缓存尚
// 未创建（未走播放列表改写）时不做事。
func (session *nativeStreamSession) noteSegmentServed(stream *nativeStreamServer, id string) {
	cache := session.existingCache()
	if cache == nil {
		return
	}
	cache.mu.Lock()
	index, known := cache.orderIndex[id]
	if known {
		cache.lastIndex = index
	}
	cache.mu.Unlock()
	if known {
		cache.prefetch(stream, session, index)
	}
}

// prefetch 向前预取 fromIndex 之后的分片（fromIndex=-1 表示从头）。
func (cache *streamSegmentCache) prefetch(stream *nativeStreamServer, session *nativeStreamSession, fromIndex int) {
	cache.mu.Lock()
	if cache.closed {
		cache.mu.Unlock()
		return
	}
	end := min(len(cache.order), fromIndex+1+streamCachePrefetchAhead)
	ids := []string{}
	for index := fromIndex + 1; index < end; index++ {
		ids = append(ids, cache.order[index])
	}
	cache.mu.Unlock()
	for _, id := range ids {
		session.mu.Lock()
		asset, found := session.assets[id]
		session.mu.Unlock()
		if !found || len(asset.data) > 0 {
			continue // 已预载到内存的分片不用落盘预取
		}
		if stream.playbackCacheHasMeta(session, asset) {
			continue // 跨会话磁盘缓存已有，播放时读盘/补缺口
		}
		cache.mu.Lock()
		_, exists := cache.entries[id]
		cache.mu.Unlock()
		if exists {
			continue
		}
		go func(id string, asset nativeStreamAsset) {
			defer func() { _ = recover() }()
			select {
			case cache.prefetchSem <- struct{}{}:
				defer func() { <-cache.prefetchSem }()
			case <-session.ctx.Done():
				return
			}
			// 等并发位期间 preload 可能已把该片下到内存，复查一次。
			session.mu.Lock()
			current, found := session.assets[id]
			session.mu.Unlock()
			if !found || len(current.data) > 0 || stream.playbackCacheHasMeta(session, current) {
				return
			}
			entry := cache.ensure(stream, session, id, asset)
			// 占住预取并发位直到下完，避免预取把源站连接打满。
			for {
				snap := entry.snapshot()
				if snap.done {
					return
				}
				select {
				case <-snap.notify:
				case <-session.ctx.Done():
					return
				}
			}
		}(id, asset)
	}
}

// ensure 返回分片缓存条目，必要时启动后台下载（单飞：同分片
// 并发请求共用一次下载；失败条目再次请求时从已下载处续传重试）。
func (cache *streamSegmentCache) ensure(stream *nativeStreamServer, session *nativeStreamSession, id string, asset nativeStreamAsset) *streamCacheEntry {
	cache.mu.Lock()
	closed := cache.closed
	entry, exists := cache.entries[id]
	if !exists {
		entry = &streamCacheEntry{
			id: id, asset: asset,
			path:       filepath.Join(cache.dir, id),
			partPath:   filepath.Join(cache.dir, id+".part"),
			notify:     make(chan struct{}),
			total:      -1,
			lastAccess: time.Now(),
		}
		cache.entries[id] = entry
	}
	cache.mu.Unlock()

	entry.mu.Lock()
	entry.lastAccess = time.Now()
	if closed {
		entry.bypass = true
	}
	shouldFetch := !closed && !entry.fetching && !entry.bypass && !(entry.done && entry.err == nil)
	if shouldFetch {
		entry.fetching = true
		entry.done = false
		entry.err = nil
	}
	entry.mu.Unlock()
	if shouldFetch {
		go stream.fetchCacheEntry(session, cache, entry)
	}
	return entry
}

// fetchCacheEntry 后台下载分片到 .part，断线自动 Range 续传重试，
// 完成后改名为正式文件。所有状态变化都广播给 tail 等待的播放器请求。
func (stream *nativeStreamServer) fetchCacheEntry(session *nativeStreamSession, cache *streamSegmentCache, entry *streamCacheEntry) {
	// 后台 goroutine：panic 隔离成 bypass，播放器回退直连，
	// 不能带崩进程，也不能让 tail 等待者永远挂着。
	defer func() {
		if recover() != nil {
			entry.mu.Lock()
			if entry.err == nil {
				entry.err = errors.New("分片缓存处理失败")
			}
			entry.bypass = true
			entry.mu.Unlock()
		}
		entry.mu.Lock()
		entry.fetching = false
		entry.done = true
		entry.signalLocked()
		entry.mu.Unlock()
	}()
	fail := func(err error, bypass bool) {
		entry.mu.Lock()
		entry.err = err
		entry.bypass = bypass
		entry.signalLocked()
		entry.mu.Unlock()
	}
	cache.mu.Lock()
	closed := cache.closed
	cache.mu.Unlock()
	if closed || session.ctx.Err() != nil {
		fail(errors.New("播放会话已结束"), true)
		return
	}
	if err := os.MkdirAll(cache.dir, 0o700); err != nil {
		fail(err, true) // 写不了盘就回退直连，不影响播放
		return
	}
	cache.mu.Lock()
	closed = cache.closed
	cache.mu.Unlock()
	if closed {
		// 与 closeCache 的删目录竞态：刚建的目录自己清掉。
		_ = os.RemoveAll(cache.dir)
		fail(errors.New("播放会话已结束"), true)
		return
	}
	ctx := providerMediaContext(withProxySource(session.ctx, session.source), session.credentials)
	ctx = context.WithValue(ctx, nativeStreamDiagnosticKey{}, nativeStreamDiagnostic{
		session: session.diagnosticID, asset: entry.asset.kind, source: session.source,
	})

	attempts := max(1, streamCacheFetchAttempts)
	var lastErr error
	for attempt := 0; attempt < attempts; attempt++ {
		if attempt > 0 {
			delay := streamCacheRetryDelay << (attempt - 1)
			select {
			case <-time.After(delay):
			case <-ctx.Done():
				fail(ctx.Err(), false)
				return
			}
		}
		done, retryable, err := stream.fetchCacheAttempt(ctx, session, cache, entry)
		if done {
			return
		}
		lastErr = err
		if !retryable || ctx.Err() != nil {
			break
		}
	}
	if lastErr == nil {
		lastErr = errors.New("分片下载失败")
	}
	entry.mu.Lock()
	bypass := entry.bypass
	entry.mu.Unlock()
	fail(lastErr, bypass)
}

// fetchCacheAttempt 单次分片下载尝试。done=true 表示已完成或已
// 标记 bypass/确定性错误（entry.err 已设置）；retryable 表示可
// 续传重试。
func (stream *nativeStreamServer) fetchCacheAttempt(ctx context.Context, session *nativeStreamSession, cache *streamSegmentCache, entry *streamCacheEntry) (done, retryable bool, err error) {
	entry.mu.Lock()
	downloaded, etag, modified := entry.downloaded, entry.etag, entry.modified
	entry.mu.Unlock()

	request, err := http.NewRequestWithContext(ctx, http.MethodGet, entry.asset.address, nil)
	if err != nil {
		entry.mu.Lock()
		entry.err, entry.bypass = err, true
		entry.mu.Unlock()
		return true, false, err
	}
	request.Header.Set("User-Agent", UserAgent)
	request.Header.Set("Referer", session.referer)
	if downloaded > 0 {
		request.Header.Set("Range", fmt.Sprintf("bytes=%d-", downloaded))
		if etag != "" {
			request.Header.Set("If-Range", etag)
		} else if modified != "" {
			request.Header.Set("If-Range", modified)
		}
	}
	response, err := stream.nativeRequest(request)
	if err != nil {
		return false, ctx.Err() == nil, err
	}
	defer response.Body.Close()

	if downloaded > 0 && response.StatusCode == http.StatusRequestedRangeNotSatisfiable {
		// 已下载字节已达/超过文件总长（上次断在完成边缘）。
		return stream.finalizeCacheEntry(session, cache, entry), false, nil
	}
	if response.StatusCode != http.StatusOK && response.StatusCode != http.StatusPartialContent {
		entry.mu.Lock()
		entry.status = response.StatusCode
		entry.mu.Unlock()
		if downloadRetryableStatus(response.StatusCode) {
			return false, true, fmt.Errorf("分片服务器返回 HTTP %d", response.StatusCode)
		}
		entry.mu.Lock()
		entry.err = fmt.Errorf("分片服务器返回 HTTP %d", response.StatusCode)
		entry.mu.Unlock()
		return true, false, entry.err
	}

	restart := downloaded > 0 && response.StatusCode == http.StatusOK
	total := int64(-1)
	if response.StatusCode == http.StatusPartialContent {
		start, _, full, valid := nativeContentRange(response.Header.Get("Content-Range"))
		if !valid || start != downloaded {
			// 续传范围对不上：清掉已下载部分，下一次尝试从头下。
			entry.mu.Lock()
			entry.downloaded, entry.total, entry.etag, entry.modified = 0, -1, "", ""
			entry.mu.Unlock()
			_ = os.Remove(entry.partPath)
			return false, true, errors.New("分片续传范围不正确")
		}
		if downloaded > 0 && ((etag != "" && response.Header.Get("ETag") != "" && response.Header.Get("ETag") != etag) ||
			(modified != "" && response.Header.Get("Last-Modified") != "" && response.Header.Get("Last-Modified") != modified)) {
			// 源文件已变化且服务器忽略 If-Range：清掉重下防拼接错位。
			entry.mu.Lock()
			entry.downloaded, entry.total, entry.etag, entry.modified = 0, -1, "", ""
			entry.mu.Unlock()
			_ = os.Remove(entry.partPath)
			return false, true, errors.New("分片源文件已变化")
		}
		total = full
	} else if response.ContentLength >= 0 {
		total = response.ContentLength
	}
	contentType := response.Header.Get("Content-Type")
	if strings.Contains(strings.ToLower(contentType), "mpegurl") || total > streamCacheSegmentMaxBytes {
		// 实际是播放列表（需改写）或分片过大：回退直连代理。
		entry.mu.Lock()
		entry.bypass = true
		entry.err = errors.New("分片不适合缓存")
		entry.mu.Unlock()
		return true, false, entry.err
	}

	cache.mu.Lock()
	closed := cache.closed
	cache.mu.Unlock()
	if closed || ctx.Err() != nil {
		return false, false, errors.New("播放会话已结束")
	}
	flags := os.O_CREATE | os.O_WRONLY
	if restart || downloaded == 0 {
		flags |= os.O_TRUNC
		downloaded = 0
	} else {
		flags |= os.O_APPEND
	}
	file, err := os.OpenFile(entry.partPath, flags, 0o600)
	if err != nil {
		entry.mu.Lock()
		entry.err, entry.bypass = err, true
		entry.mu.Unlock()
		return true, false, err
	}

	entry.mu.Lock()
	entry.status = response.StatusCode
	entry.contentType = contentType
	entry.etag = response.Header.Get("ETag")
	entry.modified = response.Header.Get("Last-Modified")
	entry.diskCacheable = playbackCacheResponseCacheable(response.Header)
	entry.total = total
	entry.downloaded = downloaded
	entry.mu.Unlock()

	buf := getStreamCopyBuffer()
	defer putStreamCopyBuffer(buf)
	first := downloaded == 0
	var finalReadErr error
	for {
		n, readErr := response.Body.Read(buf[:])
		if n > 0 {
			if first {
				first = false
				head := strings.TrimSpace(strings.TrimPrefix(string(buf[:min(n, 512)]), "\ufeff"))
				if strings.HasPrefix(head, "#EXTM3U") {
					_ = file.Close()
					_ = os.Remove(entry.partPath)
					entry.mu.Lock()
					entry.bypass = true
					entry.err = errors.New("分片实际是播放列表")
					entry.downloaded = 0
					entry.mu.Unlock()
					return true, false, entry.err
				}
			}
			written, writeErr := file.Write(buf[:n])
			downloaded += int64(written)
			entry.mu.Lock()
			entry.downloaded = downloaded
			entry.headersReady = true
			entry.signalLocked()
			entry.mu.Unlock()
			if writeErr != nil || written != n {
				_ = file.Close()
				entry.mu.Lock()
				entry.err, entry.bypass = errors.New("分片缓存写盘失败"), true
				entry.mu.Unlock()
				return true, false, entry.err
			}
			if total < 0 && downloaded > streamCacheSegmentMaxBytes {
				_ = file.Close()
				_ = os.Remove(entry.partPath)
				entry.mu.Lock()
				entry.bypass = true
				entry.err = errors.New("分片过大，不缓存")
				entry.downloaded = 0
				entry.total = -1
				entry.mu.Unlock()
				return true, false, entry.err
			}
		}
		if readErr != nil {
			finalReadErr = readErr
			break
		}
		if total >= 0 && downloaded >= total {
			break
		}
	}
	_ = file.Close()
	entry.mu.Lock()
	entry.headersReady = true
	entry.downloaded = downloaded
	entry.signalLocked()
	entry.mu.Unlock()
	if total >= 0 && downloaded == total {
		return stream.finalizeCacheEntry(session, cache, entry), false, nil
	}
	if total < 0 && errors.Is(finalReadErr, io.EOF) && downloaded > 0 {
		// chunked 响应干净读到 EOF 即完整（提前断开 Go 返回
		// unexpected EOF，走下面的续传重试）。
		return stream.finalizeCacheEntry(session, cache, entry), false, nil
	}
	if downloaded == 0 && total == 0 {
		return stream.finalizeCacheEntry(session, cache, entry), false, nil
	}
	if ctx.Err() != nil {
		return false, false, ctx.Err()
	}
	return false, true, errors.New("分片未接收完整")
}

// finalizeCacheEntry 把 .part 改名为正式缓存文件并做容量淘汰。
// 改名失败（如 Windows 上文件正被播放器请求打开）时保留 .part
// 作为正式文件，serve 时自动找得到。
func (stream *nativeStreamServer) finalizeCacheEntry(session *nativeStreamSession, cache *streamSegmentCache, entry *streamCacheEntry) bool {
	if err := os.Rename(entry.partPath, entry.path); err != nil {
		if _, statErr := os.Stat(entry.partPath); statErr != nil {
			// 文件没了（会话已释放删目录等）：标记错误，等待者收尾。
			entry.mu.Lock()
			entry.err = err
			entry.mu.Unlock()
			return true
		}
	}
	entry.mu.Lock()
	if entry.total < 0 {
		entry.total = entry.downloaded
	}
	entry.err = nil
	entry.headersReady = true
	entry.signalLocked()
	entry.mu.Unlock()
	cache.evict(entry.id)
	// VOD 分片回填跨会话磁盘缓存，下次播放直接读盘。
	stream.importPlaybackCacheSegment(session, entry)
	return true
}

// evict 在超容量/超条目数时淘汰最久未访问的已完成分片，保护
// 当前播放位置前方预取窗口内的分片与刚完成的分片。
func (cache *streamSegmentCache) evict(keepID string) {
	cache.mu.Lock()
	var totalBytes int64
	type candidate struct {
		entry      *streamCacheEntry
		downloaded int64
		lastAccess time.Time
		protected  bool
	}
	candidates := []candidate{}
	for id, entry := range cache.entries {
		entry.mu.Lock()
		downloaded, done, lastAccess := entry.downloaded, entry.done || !entry.fetching, entry.lastAccess
		entry.mu.Unlock()
		totalBytes += downloaded
		index, known := cache.orderIndex[id]
		protected := id == keepID || (known && cache.lastIndex >= 0 &&
			index > cache.lastIndex && index <= cache.lastIndex+streamCachePrefetchAhead)
		if done && !protected {
			candidates = append(candidates, candidate{entry, downloaded, lastAccess, protected})
		}
	}
	if totalBytes <= streamCacheMaxBytes && len(cache.entries) <= 2048 {
		cache.mu.Unlock()
		return
	}
	sort.Slice(candidates, func(i, j int) bool { return candidates[i].lastAccess.Before(candidates[j].lastAccess) })
	evicted := []*streamCacheEntry{}
	for _, item := range candidates {
		if totalBytes <= streamCacheMaxBytes && len(cache.entries) <= 2048 {
			break
		}
		delete(cache.entries, item.entry.id)
		totalBytes -= item.downloaded
		evicted = append(evicted, item.entry)
	}
	cache.mu.Unlock()
	for _, entry := range evicted {
		_ = os.Remove(entry.path)
		_ = os.Remove(entry.partPath)
	}
}

// parseStreamRange 解析单段 Range（bytes=start-end / start- /
// -suffix）。ok=false 表示无法解析或多段，调用方按整片处理。
func parseStreamRange(header string, total int64) (start, end int64, ranged, ok bool) {
	header = strings.TrimSpace(header)
	if header == "" {
		return 0, -1, false, true
	}
	if !strings.HasPrefix(header, "bytes=") || strings.Contains(header, ",") {
		return 0, -1, true, false
	}
	parts := strings.SplitN(strings.TrimPrefix(header, "bytes="), "-", 2)
	if len(parts) != 2 {
		return 0, -1, true, false
	}
	if parts[0] == "" {
		// suffix：最后 N 字节，需要总长。
		if total < 0 {
			return 0, -1, true, false
		}
		suffix, err := strconv.ParseInt(parts[1], 10, 64)
		if err != nil || suffix <= 0 {
			return 0, -1, true, false
		}
		start = max(0, total-suffix)
		return start, total - 1, true, true
	}
	start, err := strconv.ParseInt(parts[0], 10, 64)
	if err != nil || start < 0 {
		return 0, -1, true, false
	}
	end = -1
	if parts[1] != "" {
		end, err = strconv.ParseInt(parts[1], 10, 64)
		if err != nil || end < start {
			return 0, -1, true, false
		}
	}
	if total >= 0 && end >= total {
		end = total - 1
	}
	return start, end, true, true
}

// serveCachedSegment 用分片缓存应答播放器请求：边下载边 tail。
// 返回 false 表示应回退原直连代理（bypass）。
func (stream *nativeStreamServer) serveCachedSegment(ctx context.Context, writer http.ResponseWriter, request *http.Request, session *nativeStreamSession, id string, asset nativeStreamAsset) bool {
	cache := session.ensureCache(stream)
	entry := cache.ensure(stream, session, id, asset)

	// 等上游响应头/首块数据，期间播放器断开或会话释放则放弃。
	var snap streamCacheSnapshot
	for {
		snap = entry.snapshot()
		if snap.bypass {
			return false
		}
		if snap.headersReady || snap.done {
			break
		}
		select {
		case <-snap.notify:
		case <-ctx.Done():
			return true
		case <-session.ctx.Done():
			return true
		}
	}
	if snap.err != nil && !snap.headersReady {
		if snap.status != 0 && snap.status != http.StatusOK && snap.status != http.StatusPartialContent {
			http.Error(writer, fmt.Sprintf("媒体服务器返回 HTTP %d", snap.status), snap.status)
		} else {
			http.Error(writer, "读取媒体失败，请重试", http.StatusBadGateway)
		}
		return true
	}

	start, end, ranged, rangeOK := parseStreamRange(request.Header.Get("Range"), snap.total)
	if !rangeOK {
		ranged, start, end = false, 0, -1
	}
	if snap.total >= 0 && start >= snap.total && snap.total > 0 {
		writer.Header().Set("Content-Range", fmt.Sprintf("bytes */%d", snap.total))
		writer.WriteHeader(http.StatusRequestedRangeNotSatisfiable)
		return true
	}
	if end < 0 && snap.total >= 0 {
		end = snap.total - 1
	}

	contentType := snap.contentType
	if contentType == "" {
		contentType = asset.contentType
	}
	if contentType != "" {
		writer.Header().Set("Content-Type", contentType)
	}
	writer.Header().Set("Accept-Ranges", "bytes")
	if snap.etag != "" {
		writer.Header().Set("ETag", snap.etag)
	}
	if snap.modified != "" {
		writer.Header().Set("Last-Modified", snap.modified)
	}
	if end >= start {
		writer.Header().Set("Content-Length", strconv.FormatInt(end-start+1, 10))
	}
	if ranged && (snap.total >= 0 || start > 0) {
		// 总长未知（chunked 分片下载中）但从偏移处喂数据时也必须
		// 回 206，否则播放器按完整分片从 0 解析会错位。
		if snap.total >= 0 {
			writer.Header().Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", start, end, snap.total))
		} else if end >= start {
			writer.Header().Set("Content-Range", fmt.Sprintf("bytes %d-%d/*", start, end))
		} else {
			writer.Header().Set("Content-Range", fmt.Sprintf("bytes %d-/*", start))
		}
		writer.WriteHeader(http.StatusPartialContent)
	} else {
		writer.WriteHeader(http.StatusOK)
	}
	if request.Method == http.MethodHead {
		return true
	}

	flusher, _ := writer.(http.Flusher)
	offset := start
	buf := getStreamCopyBuffer()
	defer putStreamCopyBuffer(buf)
	var file *os.File
	defer func() {
		if file != nil {
			_ = file.Close()
		}
	}()
	openFile := func() bool {
		if file != nil {
			_ = file.Close()
			file = nil
		}
		for _, candidate := range []string{entry.path, entry.partPath} {
			if handle, err := os.Open(candidate); err == nil {
				file = handle
				return true
			}
		}
		return false
	}
	for {
		if end >= 0 && offset > end {
			return true
		}
		snap = entry.snapshot()
		if offset < snap.downloaded {
			if file == nil && !openFile() {
				if snap.done {
					return true
				}
				select {
				case <-snap.notify:
					continue
				case <-ctx.Done():
					return true
				}
			}
			want := min(int64(len(buf)), snap.downloaded-offset)
			if end >= 0 {
				want = min(want, end-offset+1)
			}
			n, readErr := file.ReadAt(buf[:want], offset)
			if n > 0 {
				if _, writeErr := writer.Write(buf[:n]); writeErr != nil {
					return true // 播放器已断开，后台下载继续供重试/seek
				}
				if flusher != nil {
					flusher.Flush()
				}
				offset += int64(n)
				continue
			}
			// 文件刚被改名/淘汰：重开一次再判断。
			if readErr != nil && !openFile() && snap.done {
				return true
			}
			if readErr != nil && snap.done {
				return true
			}
		}
		if snap.done {
			return true
		}
		select {
		case <-snap.notify:
		case <-ctx.Done():
			return true
		case <-session.ctx.Done():
			return true
		}
	}
}
