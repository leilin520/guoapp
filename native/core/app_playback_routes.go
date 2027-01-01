package core

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"net/url"
	"sort"
	"strings"
	"time"
	"unicode/utf8"
)

type nativePlaybackChoice struct {
	source          string
	danmakuID       string
	danmakuFile     string
	danmakuCached   *nativeOfflineDanmaku
	danmakuModTime  int64
	danmakuFileSize int64
	danmakuSource   string
	danmakuSeries   string
	danmakuVideo    string
	media           []ProviderMedia
	index           int
	qualities       []int
	streamSession   string
	created         time.Time
}

// 站源（尤其 TVBOX 转换的 JS/PY/CMS）返回的线路字段全部是
// 不可信输入：超长 URL/Referer、带 CRLF 的 headers、巨型
// Playlist/密钥、无上限 variants 都曾是播放器/代理的崩溃面。
// 在进入播放会话前统一钳制，坏线路直接丢弃而不是带进播放器。
const (
	nativeMaxRouteOptions  = 32
	nativeMaxMediaURLBytes = 64 << 10
	nativeMaxRefererBytes  = 8 << 10
	nativeMaxPlaylistBytes = 4 << 20
	nativeMaxMediaKeyBytes = 64
	nativeMaxRouteNameRune = 128
)

// validHeaderValue 拒绝控制字符（含 CRLF）：这类值写进
// Go/ExoPlayer 请求头会让请求构造失败甚至被原生层拒绝。
func validHeaderValue(value string, maxBytes int) bool {
	if len(value) > maxBytes {
		return false
	}
	for _, r := range value {
		if r < 0x20 || r == 0x7f {
			return false
		}
	}
	return true
}

func validHeaderName(name string) bool {
	if name == "" || len(name) > 128 {
		return false
	}
	for _, r := range name {
		if r <= ' ' || r >= 0x7f || strings.ContainsRune(`()<>@,;:\"/[]?={}`, r) {
			return false
		}
	}
	return true
}

func sanitizeReferer(raw string) string {
	raw = strings.TrimSpace(raw)
	if raw == "" || !validHeaderValue(raw, nativeMaxRefererBytes) {
		return ""
	}
	parsed, err := url.Parse(raw)
	if err != nil || (parsed.Scheme != "http" && parsed.Scheme != "https") ||
		parsed.Hostname() == "" || parsed.User != nil {
		return ""
	}
	return raw
}

func sanitizeMediaCredentials(in *MediaCredentials) *MediaCredentials {
	if in == nil {
		return nil
	}
	out := *in
	if !validHeaderValue(out.Cookie, 16<<10) {
		out.Cookie = ""
	}
	if !validHeaderValue(out.UserAgent, 1024) {
		out.UserAgent = ""
	}
	if len(out.Headers) > 0 {
		headers := make(map[string]string, len(out.Headers))
		for name, value := range out.Headers {
			if validHeaderName(name) && validHeaderValue(value, 8192) &&
				len(headers) < 16 {
				headers[name] = value
			}
		}
		out.Headers = headers
	}
	out.Referer = sanitizeReferer(out.Referer)
	if origin, err := url.Parse(strings.TrimSpace(out.Origin)); err != nil ||
		(origin.Scheme != "http" && origin.Scheme != "https") || origin.Host == "" ||
		!validHeaderValue(out.Origin, nativeMaxRefererBytes) {
		out.Origin = ""
	} else {
		out.Origin = ProviderMediaOrigin(origin)
	}
	return &out
}

func nativePlaybackChoices(media ProviderMedia, quality int) nativePlaybackChoice {
	choice := nativePlaybackChoice{qualities: []int{}}
	seen := map[string]bool{}
	qualities := map[int]bool{}
	options := media.Variants
	if len(options) > nativeMaxRouteOptions {
		options = options[:nativeMaxRouteOptions]
	}
	for _, option := range append([]ProviderMedia{media}, options...) {
		option.URL = strings.TrimSpace(option.URL)
		if len(option.URL) > nativeMaxMediaURLBytes ||
			!validHeaderValue(option.URL, nativeMaxMediaURLBytes) ||
			!IsProviderHTTPMediaURL(option.URL) {
			continue
		}
		if len(option.Playlist) > nativeMaxPlaylistBytes ||
			len(option.HLSKey) > nativeMaxMediaKeyBytes ||
			len(option.CENCKey) > nativeMaxMediaKeyBytes {
			continue
		}
		option.Referer = sanitizeReferer(option.Referer)
		option.Credentials = sanitizeMediaCredentials(option.Credentials)
		if utf8.RuneCountInString(option.Name) > nativeMaxRouteNameRune {
			option.Name = string([]rune(option.Name)[:nativeMaxRouteNameRune])
		}
		if option.Quality < 0 || option.Quality > 100000 {
			option.Quality = 0
		}
		identity := option.URL + "\x00" + option.Referer + "\x00" + hex.EncodeToString(option.CENCKey) + "\x00" + hex.EncodeToString(option.HLSKey)
		if seen[identity] {
			continue
		}
		seen[identity] = true
		option.Variants = nil
		choice.media = append(choice.media, option)
		if option.Quality > 0 {
			qualities[option.Quality] = true
		}
		if len(choice.media) >= nativeMaxRouteOptions {
			break
		}
	}
	sort.SliceStable(choice.media, func(i, j int) bool { return choice.media[i].Quality > choice.media[j].Quality })
	for value := range qualities {
		choice.qualities = append(choice.qualities, value)
	}
	sort.Sort(sort.Reverse(sort.IntSlice(choice.qualities)))
	if quality > 0 && qualities[quality] {
		filtered := make([]ProviderMedia, 0, len(choice.media))
		for _, option := range choice.media {
			if option.Quality == quality {
				filtered = append(filtered, option)
			}
		}
		choice.media = filtered
	}
	return choice
}

func (engine *nativeEngine) streamServer() (*nativeStreamServer, error) {
	engine.mu.Lock()
	defer engine.mu.Unlock()
	if engine.stream == nil {
		stream, err := newNativeStreamServer(engine.downloader)
		if err != nil {
			return nil, err
		}
		engine.stream = stream
	}
	return engine.stream, nil
}

func (engine *nativeEngine) nativeOpenPlayback(ctx context.Context, choice nativePlaybackChoice) (nativePlan, error) {
	if err := ctx.Err(); err != nil {
		return nativePlan{}, err
	}
	if choice.index < 0 || choice.index >= len(choice.media) {
		return nativePlan{}, errors.New("该集没有其他可用的播放线路")
	}
	media := choice.media[choice.index]
	if !IsProviderHTTPMediaURL(media.URL) {
		return nativePlan{}, errors.New("站源未返回有效的播放地址")
	}
	tokenBytes := make([]byte, 24)
	if _, err := rand.Read(tokenBytes); err != nil {
		return nativePlan{}, errors.New("无法初始化播放会话")
	}
	routes := make([]string, len(choice.media))
	for i, option := range choice.media {
		routes[i] = option.Name
	}
	plan := nativePlan{
		DanmakuID: choice.danmakuVideo,
		URL:       media.URL, Headers: map[string]string{"User-Agent": UserAgent, "Referer": media.Referer},
		Key: hex.EncodeToString(media.CENCKey), Quality: media.Quality, Qualities: choice.qualities,
		RouteIndex: choice.index, RouteCount: len(choice.media), Session: hex.EncodeToString(tokenBytes),
		RouteName: media.Name, Routes: routes,
	}
	if media.Credentials != nil && !media.Credentials.Expires.IsZero() {
		if !time.Now().Before(media.Credentials.Expires) {
			return nativePlan{}, errors.New("播放凭证已过期，请重新解析播放")
		}
		plan.ExpiresAt = media.Credentials.Expires.UnixMilli()
	}
	stream, err := engine.streamServer()
	if err != nil {
		return nativePlan{}, err
	}
	if err := stream.ensureLoopback(ctx); err != nil {
		return nativePlan{}, err
	}
	plan.URL, choice.streamSession = stream.nativeOpen(choice.source, media)
	if len(media.CENCKey) > 0 {
		plan.DecryptedURL = plan.URL + "?decrypt=1"
	}
	choice.created = time.Now()
	engine.registerPlayback(plan.Session, choice, stream)
	if err := ctx.Err(); err != nil {
		engine.nativeReleasePlayback(plan.Session)
		return nativePlan{}, err
	}
	if len(media.CENCKey) > 0 && ctx.Value(nativePreloadKey{}) == nil {
		go stream.warmCENC(choice.streamSession)
	}
	return plan, nil
}

func (engine *nativeEngine) registerPlayback(session string, choice nativePlaybackChoice, stream *nativeStreamServer) {
	engine.mu.Lock()
	if engine.playbacks == nil {
		engine.playbacks = map[string]nativePlaybackChoice{}
	}
	var expired []string
	for token, old := range engine.playbacks {
		if time.Since(old.created) > 12*time.Hour {
			expired = append(expired, old.streamSession)
			delete(engine.playbacks, token)
		}
	}
	if len(engine.playbacks) >= 8 {
		oldest := ""
		for token, old := range engine.playbacks {
			if oldest == "" || old.created.Before(engine.playbacks[oldest].created) {
				oldest = token
			}
		}
		expired = append(expired, engine.playbacks[oldest].streamSession)
		delete(engine.playbacks, oldest)
	}
	engine.playbacks[session] = choice
	activeStream := stream
	if activeStream == nil {
		activeStream = engine.stream
	}
	engine.mu.Unlock()
	if activeStream != nil {
		for _, token := range expired {
			if token != "" {
				activeStream.nativeRelease(token)
			}
		}
	}
}

func (engine *nativeEngine) attachLocalDecryptedStream(ctx context.Context, plan nativePlan) nativePlan {
	if !plan.Local || plan.Key == "" || plan.URL == "" {
		return plan
	}
	key, err := hex.DecodeString(plan.Key)
	if err != nil || len(key) == 0 {
		return plan
	}
	stream, err := engine.streamServer()
	if err != nil {
		return plan
	}
	if err := stream.ensureLoopback(ctx); err != nil {
		return plan
	}
	decryptedURL, streamSession := stream.nativeOpenLocalCENC(plan.URL, key)
	plan.DecryptedURL = decryptedURL
	plan.Session = streamSession
	engine.registerPlayback(plan.Session, nativePlaybackChoice{
		streamSession: streamSession,
		created:       time.Now(),
	}, stream)
	return plan
}

func (engine *nativeEngine) attachLocalPlayback(ctx context.Context, plan nativePlan, dramaID string, index int) nativePlan {
	plan = engine.attachLocalDecryptedStream(ctx, plan)
	if !plan.Local || engine.downloads == nil {
		return plan
	}
	record, file, ok := engine.downloads.recordSnapshot(dramaID, index)
	if !ok {
		return plan
	}
	cached, modTime, fileSize, hasOffline := readOfflineDanmakuWithMeta(file)
	var danmakuSource, danmakuSeries, danmakuVideo string
	if engine.downloader != nil {
		if p, found := engine.downloader.provider(record.Drama.Source); found {
			if dm, supported := providerAs[DanmakuProvider](p); supported {
				task := Task{
					DramaID:    record.Drama.ID,
					DramaTitle: record.Drama.Title,
					Chapter:    record.Chapter,
					Index:      record.Index,
				}
				if series, video, valid := dm.DanmakuIDs(task); valid {
					danmakuSource, danmakuSeries, danmakuVideo = p.Descriptor().ID, series, video
				}
			}
		}
	}
	danmakuID := danmakuVideo
	if danmakuID == "" && hasOffline {
		danmakuID = cached.EpisodeID
	}
	if danmakuID == "" {
		return plan
	}
	localFile := ""
	var danmakuCached *nativeOfflineDanmaku
	if hasOffline {
		localFile = file
		copyCached := cached
		danmakuCached = &copyCached
	}
	if plan.Session != "" {
		engine.mu.Lock()
		if choice, exists := engine.playbacks[plan.Session]; exists {
			choice.source = record.Drama.Source
			choice.danmakuID = danmakuID
			choice.danmakuFile = localFile
			choice.danmakuCached = danmakuCached
			choice.danmakuModTime = modTime
			choice.danmakuFileSize = fileSize
			choice.danmakuSource = danmakuSource
			choice.danmakuSeries = danmakuSeries
			choice.danmakuVideo = danmakuVideo
			engine.playbacks[plan.Session] = choice
		}
		engine.mu.Unlock()
	} else {
		tokenBytes := make([]byte, 24)
		if _, err := rand.Read(tokenBytes); err != nil {
			return plan
		}
		plan.Session = hex.EncodeToString(tokenBytes)
		engine.registerPlayback(plan.Session, nativePlaybackChoice{
			source:          record.Drama.Source,
			danmakuID:       danmakuID,
			danmakuFile:     localFile,
			danmakuCached:   danmakuCached,
			danmakuModTime:  modTime,
			danmakuFileSize: fileSize,
			danmakuSource:   danmakuSource,
			danmakuSeries:   danmakuSeries,
			danmakuVideo:    danmakuVideo,
			created:         time.Now(),
		}, nil)
	}
	plan.DanmakuID = danmakuID
	plan.DanmakuLocal = hasOffline
	return plan
}

func (engine *nativeEngine) nativeNextPlayback(ctx context.Context, session string) (nativePlan, error) {
	engine.mu.Lock()
	choice, exists := engine.playbacks[session]
	engine.mu.Unlock()
	if !exists {
		return nativePlan{}, errors.New("播放线路已失效，请重新解析播放")
	}
	choice.index++
	return engine.nativeOpenPlayback(ctx, choice)
}

// nativeSelectPlayback 手动换源：切到同一集的第 route 条线路。
func (engine *nativeEngine) nativeSelectPlayback(ctx context.Context, session string, route int) (nativePlan, error) {
	engine.mu.Lock()
	choice, exists := engine.playbacks[session]
	engine.mu.Unlock()
	if !exists {
		return nativePlan{}, errors.New("播放线路已失效，请重新解析播放")
	}
	if route < 0 || route >= len(choice.media) {
		return nativePlan{}, errors.New("该集没有这条播放线路")
	}
	choice.index = route
	return engine.nativeOpenPlayback(ctx, choice)
}

func (engine *nativeEngine) nativeReleasePlayback(session string) {
	engine.mu.Lock()
	choice, exists := engine.playbacks[session]
	delete(engine.playbacks, session)
	stream := engine.stream
	engine.mu.Unlock()
	if exists && stream != nil && choice.streamSession != "" {
		stream.nativeRelease(choice.streamSession)
	}
}
