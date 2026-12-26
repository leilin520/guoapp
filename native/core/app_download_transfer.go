package core

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

type nativeDownloadAsset struct {
	address string
	name    string
	data    []byte
	key     bool
}

type nativeDownloadBundle struct {
	assets    []nativeDownloadAsset
	playlists map[string][]byte
	quality   int
}

type nativeDownloadFileState struct {
	URL       string `json:"url"`
	Validator string `json:"validator"`
	Total     int64  `json:"total"`
	Complete  bool   `json:"complete"`
}

func (manager *nativeDownloads) transferMedia(ctx context.Context, job nativeDownloadJob, media ProviderMedia) (nativeDownloadResult, error) {
	ctx = providerMediaContext(ctx, media.Credentials)
	bundle := nativeDownloadBundle{quality: media.Quality, playlists: map[string][]byte{}}
	parsed, err := url.Parse(media.URL)
	if err != nil || !IsProviderHTTPMediaURL(media.URL) {
		return nativeDownloadResult{}, errors.New("下载地址无效")
	}
	hls := media.Playlist != "" || strings.HasSuffix(strings.ToLower(parsed.Path), ".m3u8")
	entry := "media.mp4"
	if hls {
		bundle, err = manager.downloadBundle(ctx, media, job.Quality)
		if err != nil {
			return nativeDownloadResult{}, err
		}
		entry = "index.m3u8"
	} else {
		bundle.assets = []nativeDownloadAsset{{address: media.URL, name: entry}}
	}
	directory := manager.jobDirectory(job)
	hasher := sha256.New()
	var sep [1]byte
	_, _ = io.WriteString(hasher, entry)
	_, _ = hasher.Write(sep[:])
	_, _ = io.WriteString(hasher, media.URL)
	_, _ = hasher.Write(sep[:])
	_, _ = io.WriteString(hasher, hex.EncodeToString(media.CENCKey))
	_, _ = hasher.Write(sep[:])
	_, _ = io.WriteString(hasher, strconv.Itoa(bundle.quality))
	if hls {
		for _, asset := range bundle.assets {
			_, _ = hasher.Write(sep[:])
			_, _ = io.WriteString(hasher, asset.address)
			_, _ = hasher.Write(sep[:])
			_, _ = hasher.Write(asset.data)
		}
		encoded, _ := json.Marshal(bundle.playlists)
		_, _ = hasher.Write(sep[:])
		_, _ = hasher.Write(encoded)
	}
	var fingerprint [sha256.Size]byte
	hasher.Sum(fingerprint[:0])
	fingerprintHex := hex.EncodeToString(fingerprint[:])
	marker := filepath.Join(directory, ".bundle")
	previous, _ := os.ReadFile(marker)
	if len(previous) > 0 && string(previous) != fingerprintHex {
		if err := os.RemoveAll(directory); err != nil {
			return nativeDownloadResult{}, errors.New("无法替换旧的下载文件")
		}
	}
	if err := os.MkdirAll(directory, 0700); err != nil {
		return nativeDownloadResult{}, errors.New("无法创建下载文件，请检查存储空间")
	}
	if err := nativeDownloadWrite(marker, []byte(fingerprintHex)); err != nil {
		return nativeDownloadResult{}, err
	}
	var completedBytes int64
	if hls && len(bundle.assets) > 1 {
		totalAssets := len(bundle.assets)
		workers := min(4, totalAssets)
		workCtx, cancelWork := context.WithCancel(ctx)
		defer cancelWork()
		tasks := make(chan int, totalAssets)
		for index := range bundle.assets {
			tasks <- index
		}
		close(tasks)
		var (
			doneCount    atomic.Int64
			doneBytes    atomic.Int64
			lastReportNs atomic.Int64
			firstErrMu   sync.Mutex
			firstErr     error
			wg           sync.WaitGroup
		)
		setErr := func(e error) {
			firstErrMu.Lock()
			if firstErr == nil {
				firstErr = e
				cancelWork()
			}
			firstErrMu.Unlock()
		}
		for range workers {
			wg.Add(1)
			go func() {
				defer wg.Done()
				for index := range tasks {
					if workCtx.Err() != nil {
						return
					}
					asset := bundle.assets[index]
					target := filepath.Join(directory, asset.name)
					var size int64
					var assetErr error
					if asset.data != nil {
						assetErr = writeNativeCacheFile(target, asset.data)
						size = int64(len(asset.data))
					} else {
						size, assetErr = manager.downloadSegment(workCtx, asset.address, media.Referer, target, asset.key)
					}
					if assetErr != nil {
						setErr(assetErr)
						return
					}
					curBytes := doneBytes.Add(size)
					curCount := doneCount.Add(1)
					now := time.Now().UnixNano()
					prev := lastReportNs.Load()
					if curCount == int64(totalAssets) || (now-prev >= int64(150*time.Millisecond) && lastReportNs.CompareAndSwap(prev, now)) {
						manager.progress(job.ID, curBytes, 0, float64(curCount)/float64(totalAssets))
					}
				}
			}()
		}
		wg.Wait()
		if firstErr != nil {
			return nativeDownloadResult{}, firstErr
		}
		completedBytes = doneBytes.Load()
	} else {
		var lastReport time.Time
		for index, asset := range bundle.assets {
			if err := ctx.Err(); err != nil {
				return nativeDownloadResult{}, err
			}
			target := filepath.Join(directory, asset.name)
			var size int64
			if asset.data != nil {
				err = nativeDownloadWrite(target, asset.data)
				size = int64(len(asset.data))
			} else {
				size, err = manager.downloadFile(ctx, asset.address, media.Referer, target, asset.key, func(received, total int64) {
					now := time.Now()
					if received < total && !lastReport.IsZero() && now.Sub(lastReport) < 150*time.Millisecond {
						return
					}
					lastReport = now
					progress := 0.0
					if total > 0 {
						progress = min(1, float64(received)/float64(total))
					}
					if hls {
						progress = (float64(index) + progress) / float64(len(bundle.assets))
					}
					overallTotal := int64(0)
					if !hls {
						overallTotal = total
					}
					manager.progress(job.ID, completedBytes+received, overallTotal, progress)
				})
			}
			if err != nil {
				return nativeDownloadResult{}, err
			}
			completedBytes += size
			manager.progress(job.ID, completedBytes, 0, float64(index+1)/float64(len(bundle.assets)))
		}
	}
	if err := ctx.Err(); err != nil {
		return nativeDownloadResult{}, err
	}
	for name, body := range bundle.playlists {
		if err := nativeDownloadWrite(filepath.Join(directory, name), body); err != nil {
			return nativeDownloadResult{}, err
		}
	}
	manager.progress(job.ID, completedBytes, completedBytes, 1)
	return nativeDownloadResult{file: entry, key: hex.EncodeToString(media.CENCKey), quality: bundle.quality}, nil
}

func (manager *nativeDownloads) downloadSegment(ctx context.Context, address, referer, target string, key bool) (int64, error) {
	if info, err := os.Stat(target); err == nil && info.Mode().IsRegular() && info.Size() > 0 && (!key || info.Size() == 16) {
		return info.Size(), nil
	}
	size, err := manager.downloadWithRetry(ctx, address, referer, target, key, nil)
	if err != nil {
		return size, err
	}
	// 分片的续传元数据只在未完成时需要，完成即删，避免分片目录
	// 里堆满 .json；删失败也无害（下次先命中上面的已完成检查）。
	_ = os.Remove(target + ".json")
	return size, nil
}

func nativeDownloadValidator(header http.Header) string {
	if value := header.Get("ETag"); value != "" && !strings.HasPrefix(value, "W/") {
		return value
	}
	if value := header.Get("Last-Modified"); value != "" {
		if _, err := http.ParseTime(value); err == nil {
			return value
		}
	}
	return ""
}

func nativeDownloadRange(value string) (int64, int64, int64, bool) {
	var start, end, total int64
	if count, err := fmt.Sscanf(value, "bytes %d-%d/%d", &start, &end, &total); err != nil || count != 3 {
		return 0, 0, 0, false
	}
	return start, end, total, start >= 0 && end >= start && total > end
}

func (manager *nativeDownloads) downloadFile(ctx context.Context, address, referer, target string, key bool, progress func(int64, int64)) (int64, error) {
	var metadata nativeDownloadFileState
	if data, err := os.ReadFile(target + ".json"); err == nil {
		_ = json.Unmarshal(data, &metadata)
	}
	if metadata.URL == address && metadata.Complete {
		if info, err := os.Stat(target); err == nil && info.Size() == metadata.Total && info.Size() > 0 && (!key || info.Size() == 16) {
			if progress != nil {
				progress(info.Size(), info.Size())
			}
			return info.Size(), nil
		}
	}
	return manager.downloadWithRetry(ctx, address, referer, target, key, progress)
}

// downloadResumeState 读取续传状态：元数据与 .part 大小匹配同一
// 地址时返回可续传偏移。无 validator 也允许续传（不少 CDN 不给
// ETag/Last-Modified），靠续传响应校验总长一致兜底；总长未知
// （chunked）时无法校验，保守从头下。密钥不续传（16 字节重下即可）。
func downloadResumeState(address, target string, key bool) (int64, nativeDownloadFileState) {
	var metadata nativeDownloadFileState
	if data, err := os.ReadFile(target + ".json"); err == nil {
		_ = json.Unmarshal(data, &metadata)
	}
	if metadata.URL != address || key {
		return 0, nativeDownloadFileState{}
	}
	info, err := os.Stat(target + ".part")
	if err != nil || info.Size() <= 0 {
		return 0, metadata
	}
	if metadata.Total <= 0 || info.Size() > metadata.Total {
		return 0, nativeDownloadFileState{}
	}
	return info.Size(), metadata
}

// downloadWithRetry 是单文件/分片的重试+断点续传循环：瞬时失败
// 退避后从 .part 续传，服务器拒绝续传则清掉 .part 从头重下
// （restart 不占重试次数，但单独限次防死循环），确定性错误与
// ctx 取消立即返回。最终失败时 .part 与元数据保留，用户点继续
// 下载仍可续传。
func (manager *nativeDownloads) downloadWithRetry(ctx context.Context, address, referer, target string, key bool, progress func(int64, int64)) (int64, error) {
	if !IsProviderHTTPMediaURL(address) {
		return 0, errors.New("媒体下载地址无效")
	}
	attempts := max(1, downloadMaxAttempts)
	restarts := 0
	var lastErr error
	for attempt := 0; attempt < attempts; attempt++ {
		if err := ctx.Err(); err != nil {
			return 0, err
		}
		offset, metadata := downloadResumeState(address, target, key)
		if offset > 0 && metadata.Total == offset {
			// 上次已下满但没来得及改名（崩溃/被杀），直接落盘完成。
			if err := os.Rename(target+".part", target); err == nil {
				metadata.Complete = true
				encoded, _ := json.Marshal(metadata)
				_ = nativeDownloadWrite(target+".json", encoded)
				if progress != nil {
					progress(offset, offset)
				}
				return offset, nil
			}
			offset, metadata = 0, nativeDownloadFileState{}
		}
		result := manager.downloadFileAttempt(ctx, address, referer, target, key, offset, metadata, progress)
		if result.err == nil {
			return result.size, nil
		}
		lastErr = result.err
		if ctx.Err() != nil {
			return result.size, ctx.Err()
		}
		if result.restart {
			restarts++
			if restarts > 2 {
				return result.size, errors.New("服务器无法恢复下载，请重试")
			}
			_ = os.Remove(target + ".part")
			_ = os.Remove(target + ".json")
			attempt-- // restart 不占重试次数
			continue
		}
		if !result.retryable || attempt == attempts-1 {
			return result.size, result.err
		}
		if err := sleepDownloadRetry(ctx, downloadRetryDelay(attempt, result.retryAfter)); err != nil {
			return result.size, err
		}
	}
	return 0, lastErr
}

func (manager *nativeDownloads) downloadFileAttempt(ctx context.Context, address, referer, target string, key bool, offset int64, old nativeDownloadFileState, progress func(int64, int64)) downloadAttemptResult {
	fail := func(size int64, retryable bool, err error) downloadAttemptResult {
		return downloadAttemptResult{size: size, retryable: retryable, err: err}
	}
	requestCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	inactivity := time.AfterFunc(30*time.Second, cancel)
	defer inactivity.Stop()
	request, err := http.NewRequestWithContext(requestCtx, http.MethodGet, address, nil)
	if err != nil {
		return fail(0, false, err)
	}
	request.Header.Set("User-Agent", UserAgent)
	request.Header.Set("Referer", referer)
	request.Header.Set("Accept-Encoding", "identity")
	if offset > 0 {
		request.Header.Set("Range", fmt.Sprintf("bytes=%d-", offset))
		if old.Validator != "" {
			request.Header.Set("If-Range", old.Validator)
		}
	}
	client := *manager.engine.downloader.client
	client.Timeout = 0
	response, err := manager.engine.downloader.doMediaRequestWithClient(request, &client)
	if err != nil {
		if ctx.Err() != nil {
			return fail(0, false, ctx.Err())
		}
		if requestCtx.Err() != nil {
			manager.engine.downloader.resetClientConnections(&client)
			return fail(offset, true, errors.New("下载连接 30 秒没有响应，正在自动重试"))
		}
		var transport *url.Error
		if errors.As(err, &transport) {
			return fail(offset, true, fmt.Errorf("下载连接失败：%w", transport.Err))
		}
		return fail(offset, true, err)
	}
	defer response.Body.Close()
	if offset > 0 && (response.StatusCode == http.StatusRequestedRangeNotSatisfiable || response.StatusCode == http.StatusPreconditionFailed) {
		return downloadAttemptResult{restart: true, err: errors.New("服务器拒绝续传，重新下载")}
	}
	if response.StatusCode != http.StatusOK && response.StatusCode != http.StatusPartialContent {
		result := fail(offset, downloadRetryableStatus(response.StatusCode), nativeDownloadError(response.StatusCode))
		result.retryAfter = downloadRetryAfter(response.Header)
		return result
	}
	if response.StatusCode == http.StatusOK {
		// 服务器忽略 Range（或无续传）：从头写，覆盖旧 .part。
		offset = 0
	}
	if encoding := response.Header.Get("Content-Encoding"); encoding != "" && encoding != "identity" {
		return fail(offset, false, errors.New("服务器返回了压缩媒体响应，无法安全续传"))
	}
	contentType := strings.ToLower(response.Header.Get("Content-Type"))
	if !key && (strings.Contains(contentType, "text/html") || strings.Contains(contentType, "application/json")) {
		return fail(offset, false, fmt.Errorf("下载地址返回的类型是 %s，不是视频，请刷新下载地址后重试", Truncate(contentType, 64)))
	}
	total := response.ContentLength
	validator := nativeDownloadValidator(response.Header)
	if response.StatusCode == http.StatusPartialContent {
		start, end, full, valid := nativeDownloadRange(response.Header.Get("Content-Range"))
		if !valid || start != offset || (response.ContentLength >= 0 && response.ContentLength != end-start+1) {
			if offset > 0 {
				return downloadAttemptResult{restart: true, err: errors.New("服务器返回的续传范围不正确，重新下载")}
			}
			return fail(0, true, errors.New("服务器返回的下载范围不正确，正在自动重试"))
		}
		if offset > 0 && ((validator != "" && old.Validator != "" && validator != old.Validator) || (old.Total > 0 && old.Total != full)) {
			return downloadAttemptResult{restart: true, err: errors.New("源文件已变化，重新下载")}
		}
		total = full
	}
	if key && (total > 64 || offset > 0) {
		return fail(0, false, errors.New("视频密钥格式无效"))
	}
	metadata := nativeDownloadFileState{URL: address, Validator: validator, Total: total}
	encoded, _ := json.Marshal(metadata)
	if err := nativeDownloadWrite(target+".json", encoded); err != nil {
		return fail(offset, false, err)
	}
	flags := os.O_CREATE | os.O_WRONLY
	if offset == 0 {
		flags |= os.O_TRUNC
	} else {
		flags |= os.O_APPEND
	}
	file, err := os.OpenFile(target+".part", flags, 0600)
	if err != nil {
		return fail(offset, false, errors.New("无法写入下载文件，请检查存储空间"))
	}
	received := offset
	buf := getStreamCopyBuffer()
	defer putStreamCopyBuffer(buf)
	buffer := buf[:]
	retryable := false
	for {
		n, readErr := response.Body.Read(buffer)
		if n > 0 {
			if key && received+int64(n) > 64 {
				err = errors.New("视频密钥过大")
				break
			}
			written, writeErr := file.Write(buffer[:n])
			received += int64(written)
			if writeErr != nil || written != n {
				err = errors.New("写入下载文件失败，请检查剩余空间")
				break
			}
			inactivity.Reset(30 * time.Second)
			if progress != nil {
				progress(received, total)
			}
		}
		if readErr != nil {
			if readErr != io.EOF {
				if ctx.Err() == nil {
					manager.engine.downloader.resetClientConnections(&client)
				}
				err = errors.New("媒体文件未接收完整，正在自动重试")
				retryable = true
			}
			break
		}
	}
	if err == nil && ctx.Err() != nil {
		err = ctx.Err()
	}
	if err == nil && requestCtx.Err() != nil {
		err = errors.New("下载连接 30 秒没有响应，正在自动重试")
		retryable = true
	}
	if err == nil && (received == 0 || (total >= 0 && received != total)) {
		err = errors.New("媒体文件未接收完整，正在自动重试")
		retryable = true
	}
	if err == nil && key && received != 16 {
		err = errors.New("视频密钥长度无效")
		retryable = false
	}
	if err == nil {
		err = file.Sync()
	}
	closeErr := file.Close()
	if err != nil {
		// .part 保留，下一次尝试（或用户继续下载）从 received 续传。
		return fail(received, retryable && ctx.Err() == nil, err)
	}
	if closeErr != nil {
		return fail(received, false, closeErr)
	}
	if err = os.Rename(target+".part", target); err != nil {
		return fail(received, false, err)
	}
	metadata.Complete, metadata.Total = true, received
	encoded, _ = json.Marshal(metadata)
	if err = nativeDownloadWrite(target+".json", encoded); err != nil {
		return fail(received, false, err)
	}
	return downloadAttemptResult{size: received}
}

func (manager *nativeDownloads) downloadPlaylist(ctx context.Context, address, referer string) (string, string, error) {
	var lastErr error
	for attempt := 0; attempt < max(1, downloadPlaylistAttempts); attempt++ {
		if attempt > 0 {
			if err := sleepDownloadRetry(ctx, downloadRetryDelay(attempt-1, 0)); err != nil {
				return "", "", err
			}
		}
		body, base, err := manager.engine.downloader.fetchMediaPlaylist(ctx, address, referer)
		if err == nil {
			return body, base, nil
		}
		lastErr = err
		if ctx.Err() != nil {
			return "", "", ctx.Err()
		}
		var playlistErr *PlaylistError
		if errors.As(err, &playlistErr) {
			// 地址返回的不是播放列表，重试也不会变。
			return "", "", err
		}
		if message := err.Error(); strings.Contains(message, " HTTP 4") &&
			!strings.Contains(message, " HTTP 408") && !strings.Contains(message, " HTTP 429") {
			// 4xx 是确定性失败（地址失效/被拒），不退避重试拖慢报错。
			return "", "", err
		}
	}
	return "", "", lastErr
}
