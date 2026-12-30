package core

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"
)

// nativeProbeResult 是一条播放源的探活结果（详情页排序/展示用）。
type nativeProbeResult struct {
	OK             bool     `json:"ok"`
	LatencyMS      int64    `json:"latencyMs"`
	BytesPerSecond int64    `json:"bytesPerSecond"`
	RouteCount     int      `json:"routeCount"`
	Routes         []string `json:"routes,omitempty"`
	Error          string   `json:"error,omitempty"`
}

const nativeProbeLimit = 512 << 10

// 慢线路早停门槛：已采到足够样本（128KB 且耗时 ≥600ms）后
// 速度估计已稳定，继续读满 512KB 只费流量/电量并拖慢探活
// 排序。快线路（600ms 内读满）与播放列表仍读满上限，
// 估计口径不变。
const (
	nativeProbeEarlyStopBytes   = 128 << 10
	nativeProbeEarlyStopElapsed = 600 * time.Millisecond
)

// nativeProbeSlots 全局限制同时探活的线路数：详情页与播放页
// 可能同时探活，Dart 侧各自并发 3 条会叠加成 6 路
// playerContent 并行（JS 多实例/PY 排队/站源限流），
// 某些线路在这种压力下容易把进程拖到被系统杀掉。
// 探活是后台优化，宁可排队/超时报不可用，也不抢播放解析。
var nativeProbeSlots = make(chan struct{}, 3)

// nativeProbe 解析某一集并实际拉一段媒体，测这条播放源是否可用与速度。
// 不建播放会话、不占播放解析的单飞序列，详情页可并发探多条源。
func (engine *nativeEngine) nativeProbe(ctx context.Context, input nativeInput) (nativeProbeResult, error) {
	if _, _, valid := SplitProviderDramaID(input.Drama.ID); !valid {
		return nativeProbeResult{}, errors.New("剧集信息无效")
	}
	select {
	case nativeProbeSlots <- struct{}{}:
		defer func() { <-nativeProbeSlots }()
	case <-ctx.Done():
		return nativeProbeResult{Error: "线路检测排队超时"}, nil
	}
	ctx = context.WithValue(ctx, BackgroundCatalogKey{}, true)
	task := Task{DramaID: input.Drama.ID, DramaTitle: input.Drama.Title, Chapter: input.Chapter, Index: input.Index}
	media, err := engine.downloader.resolveProviderMedia(ctx, task)
	if err != nil {
		return nativeProbeResult{Error: PublicError(err).Error()}, nil
	}
	choice := nativePlaybackChoices(media, input.Quality)
	if len(choice.media) == 0 {
		return nativeProbeResult{Error: "站源未返回有效的播放地址"}, nil
	}
	result := nativeProbeResult{RouteCount: len(choice.media)}
	for _, option := range choice.media {
		result.Routes = append(result.Routes, option.Name)
	}
	probeCtx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	latency, speed, err := engine.probeMedia(probeCtx, SourceFromDramaID(task.DramaID), choice.media[0])
	if err != nil {
		result.Error = err.Error()
		return result, nil
	}
	result.OK = true
	result.LatencyMS = latency.Milliseconds()
	result.BytesPerSecond = speed
	return result, nil
}

// probeMedia 拉媒体开头一段（HLS 先取播放列表再拉第一个分片），
// 返回首字节延迟与吞吐速度。
func (engine *nativeEngine) probeMedia(ctx context.Context, source string, media ProviderMedia) (time.Duration, int64, error) {
	address := media.URL
	playlist := media.Playlist
	for depth := 0; depth < 3; depth++ {
		var body []byte
		var contentType, finalURL string
		var latency, elapsed time.Duration
		var err error
		if playlist != "" {
			body, finalURL = []byte(playlist), address
			playlist = ""
		} else {
			body, contentType, finalURL, latency, elapsed, err = engine.probeFetch(ctx, source, media, address)
			if err != nil {
				return 0, 0, err
			}
		}
		text := strings.TrimSpace(strings.TrimPrefix(string(body), "\ufeff"))
		isPlaylist := strings.HasPrefix(text, "#EXTM3U") ||
			strings.Contains(strings.ToLower(contentType), "mpegurl")
		if !isPlaylist {
			if len(body) == 0 {
				return 0, 0, errors.New("媒体为空")
			}
			if body[0] == '<' {
				return 0, 0, errors.New("返回的不是媒体内容")
			}
			return latency, probeSpeed(int64(len(body)), elapsed), nil
		}
		if !strings.HasPrefix(text, "#EXTM3U") {
			return 0, 0, errors.New("播放列表无效")
		}
		next := ""
		for _, line := range strings.Split(text, "\n") {
			line = strings.TrimSpace(line)
			if line != "" && !strings.HasPrefix(line, "#") {
				next = line
				break
			}
		}
		if next == "" {
			return 0, 0, errors.New("播放列表没有分片")
		}
		base, parseErr := url.Parse(finalURL)
		if parseErr != nil {
			return 0, 0, errors.New("媒体地址无效")
		}
		reference, parseErr := url.Parse(next)
		if parseErr != nil {
			return 0, 0, errors.New("分片地址无效")
		}
		address = base.ResolveReference(reference).String()
		// 下一轮：master 列表再取一层，媒体分片直接测速。
	}
	return 0, 0, errors.New("播放列表层级过深")
}

func probeSpeed(bytesCount int64, elapsed time.Duration) int64 {
	if elapsed < 20*time.Millisecond {
		elapsed = 20 * time.Millisecond
	}
	return int64(float64(bytesCount) / elapsed.Seconds())
}

func (engine *nativeEngine) probeFetch(ctx context.Context, source string, media ProviderMedia, address string) ([]byte, string, string, time.Duration, time.Duration, error) {
	if !IsProviderHTTPMediaURL(address) {
		return nil, "", "", 0, 0, errors.New("媒体地址无效")
	}
	requestCtx := providerMediaContext(withProxySource(ctx, source), media.Credentials)
	request, err := http.NewRequestWithContext(requestCtx, http.MethodGet, address, nil)
	if err != nil {
		return nil, "", "", 0, 0, errors.New("媒体地址无效")
	}
	request.Header.Set("Referer", media.Referer)
	request.Header.Set("Range", "bytes=0-524287")
	start := time.Now()
	response, err := engine.downloader.doMediaRequest(request)
	if err != nil {
		return nil, "", "", 0, 0, errors.New("连接媒体失败")
	}
	defer response.Body.Close()
	latency := time.Since(start)
	if response.StatusCode != http.StatusOK && response.StatusCode != http.StatusPartialContent {
		_, _ = io.Copy(io.Discard, io.LimitReader(response.Body, 64<<10))
		return nil, "", "", 0, 0, errors.New("媒体返回 HTTP " + response.Status)
	}
	body, err := readProbeBody(response.Body, response.Header.Get("Content-Type"), start)
	elapsed := time.Since(start)
	if err != nil && len(body) == 0 {
		return nil, "", "", 0, 0, errors.New("读取媒体失败")
	}
	finalURL := address
	if response.Request != nil && response.Request.URL != nil {
		finalURL = response.Request.URL.String()
	}
	return body, response.Header.Get("Content-Type"), finalURL, latency, elapsed, nil
}

// readProbeBody 读取探活响应体（上限 nativeProbeLimit）。
// 媒体分片满足早停门槛即停读；播放列表（Content-Type 或
// #EXTM3U 开头）必须读全才能解析分片地址，不早停。
func readProbeBody(reader io.Reader, contentType string, start time.Time) ([]byte, error) {
	playlist := strings.Contains(strings.ToLower(contentType), "mpegurl")
	body := make([]byte, 0, 64<<10)
	buffer := make([]byte, 32<<10)
	for len(body) < nativeProbeLimit {
		chunk := buffer
		if remaining := nativeProbeLimit - len(body); remaining < len(chunk) {
			chunk = chunk[:remaining]
		}
		count, err := reader.Read(chunk)
		if count > 0 {
			body = append(body, chunk[:count]...)
		}
		if err != nil {
			if err == io.EOF {
				return body, nil
			}
			return body, err
		}
		if playlist || len(body) < nativeProbeEarlyStopBytes {
			continue
		}
		if time.Since(start) < nativeProbeEarlyStopElapsed {
			continue
		}
		trimmed := bytes.TrimSpace(bytes.TrimPrefix(body, []byte("\ufeff")))
		if bytes.HasPrefix(trimmed, []byte("#EXTM3U")) {
			playlist = true
			continue
		}
		return body, nil
	}
	return body, nil
}
