package core

// 下载重试与断点续传策略：单文件（MP4/密钥）与 HLS 分片共用同一
// 条 attempt 循环（见 app_download_transfer.go 的 downloadWithRetry）。
// 连接断开、30 秒无数据、HTTP 408/429/5xx 等瞬时失败自动退避重试，
// 每次重试都从 .part 已落盘字节处用 Range 续传（有 validator 时带
// If-Range；无 validator 时校验续传总长一致，服务器忽略 Range 返回
// 200 则截断重下）；4xx、内容类型不对、写盘失败等确定性错误不重试，
// 立即上报，避免无谓等待。用户暂停/取消（ctx 取消）永不重试。

import (
	"context"
	"math/rand/v2"
	"net/http"
	"strconv"
	"strings"
	"time"
)

// 以下为包级变量而非常量，方便测试把退避压到毫秒级。
var (
	// downloadMaxAttempts 是单个文件/分片的总尝试次数（含首次）。
	downloadMaxAttempts = 6
	// downloadRetryBaseDelay 是第一次重试前的退避基数，之后翻倍。
	downloadRetryBaseDelay = time.Second
	// downloadRetryMaxDelay 是单次退避上限（Retry-After 另有上限）。
	downloadRetryMaxDelay = 30 * time.Second
	// downloadPlaylistAttempts 是下载前抓播放列表的总尝试次数。
	downloadPlaylistAttempts = 4
)

// downloadAttemptResult 是单次下载尝试的结果。restart 表示服务器
// 拒绝续传（416/412、validator 或总长变化、续传范围不正确），
// 调用方应清掉 .part 从头重下；retryable 表示瞬时失败，退避后
// 从 .part 处续传重试。
type downloadAttemptResult struct {
	size       int64
	restart    bool
	retryable  bool
	retryAfter time.Duration
	err        error
}

// downloadRetryableStatus 判断 HTTP 状态是否值得退避重试。
func downloadRetryableStatus(status int) bool {
	switch status {
	case http.StatusRequestTimeout, // 408
		http.StatusTooManyRequests,     // 429
		http.StatusInternalServerError, // 500
		http.StatusBadGateway,          // 502
		http.StatusServiceUnavailable,  // 503
		http.StatusGatewayTimeout:      // 504
		return true
	}
	return false
}

// downloadRetryAfter 解析 Retry-After（秒数或 HTTP 日期），上限
// 60 秒，解析失败返回 0。
func downloadRetryAfter(header http.Header) time.Duration {
	value := strings.TrimSpace(header.Get("Retry-After"))
	if value == "" {
		return 0
	}
	if seconds, err := strconv.Atoi(value); err == nil {
		if seconds <= 0 {
			return 0
		}
		return min(time.Duration(seconds)*time.Second, 60*time.Second)
	}
	if when, err := http.ParseTime(value); err == nil {
		if delay := time.Until(when); delay > 0 {
			return min(delay, 60*time.Second)
		}
	}
	return 0
}

// downloadRetryDelay 计算第 retry 次重试（从 0 起）前的退避：
// 基数翻倍封顶后加 0~50% 抖动，避免多个分片同时重试打爆源站；
// 服务器给了 Retry-After 时以它为准（不小于计算值）。
func downloadRetryDelay(retry int, retryAfter time.Duration) time.Duration {
	delay := downloadRetryBaseDelay << min(retry, 10)
	if delay > downloadRetryMaxDelay || delay <= 0 {
		delay = downloadRetryMaxDelay
	}
	if jitter := int64(delay) / 2; jitter > 0 {
		delay += time.Duration(rand.Int64N(jitter))
	}
	if retryAfter > delay {
		delay = retryAfter
	}
	return delay
}

// sleepDownloadRetry 可被 ctx 取消打断地等待退避。
func sleepDownloadRetry(ctx context.Context, delay time.Duration) error {
	if delay <= 0 {
		return ctx.Err()
	}
	timer := time.NewTimer(delay)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-timer.C:
		return nil
	}
}
