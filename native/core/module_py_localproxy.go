package core

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"path"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

// TVBox/FongMi localProxy 协议支持。
//
// 依赖本地代理的 PY 源（典型：密文 m3u8 需源自己解密改写）
// 在 playerContent 里返回宿主代理地址，惯例形态：
//
//	http://127.0.0.1:9978/proxy?do=py&url=<密文m3u8地址>
//	proxy://do=py&url=...
//
// 播放器请求该地址时，宿主把 query 参数以 dict 交给源的
// localProxy(params)，源返回 [code, mime, body, headers]
// 四元组（body 可为 str/bytes）。映匣/FongMi 在 9978 端口提供
// 这个服务；多端版不占用固定端口（避免与同机其它 TVBox 宿主
// 冲突），改为在 pyHostCall 拦截 playerContent 结果：识别
// localProxy 形态的播放地址后，登记一个随机 token 会话并把
// 地址改写为本机随机端口的 http://127.0.0.1:<port>/pyproxy/
// <token>.m3u8，播放器/流服务请求时再转调源的 localProxy。
// 返回的 m3u8 里若再出现 localProxy 形态的分片/密钥地址，
// 同样逐个改写登记；相对分片按 params["url"]（原始列表地址）
// 解析成绝对地址，与列表本在原地址时的 HLS 语义一致。
//
// getProxyUrl() 垫片返回标准形态 http://127.0.0.1:9978/proxy?
// do=py（见 module_py_bootstrap.go），源拼出的地址即被这里
// 识别改写；源自己硬编码 9978 地址（草莓视频即如此）同样识别。

const (
	// 上限须覆盖长 VOD 的全部分片（2 小时/2 秒一片约 3600 个），
	// 否则改写列表时就会把靠前分片的 token 淘汰掉、播放 410。
	pyLocalProxyMaxSessions = 16384
	pyLocalProxyTTL         = 24 * time.Hour
	// localProxy 单次返回上限（分片经代理时一片通常几 MB）。
	pyLocalProxyMaxBody = 64 << 20
)

type pyLocalProxySession struct {
	moduleID string
	code     []byte
	extend   string
	params   map[string]string
	// ext 非空时覆盖按内层地址猜的扩展名（封面改写用：
	// 内层无图片后缀时也要 .jpg，不能落到 .m3u8）。
	ext     string
	created time.Time
	key     string
}

type pyLocalProxyServer struct {
	mu       sync.Mutex
	origin   string
	sessions map[string]*pyLocalProxySession
	byKey    map[string]string
}

var pyLocalProxy = &pyLocalProxyServer{
	sessions: map[string]*pyLocalProxySession{},
	byKey:    map[string]string{},
}

// pyLocalProxySessionKey 同一源同一参数的重复登记（列表刷新
// 会把同一批分片再登记一遍）复用已有 token，不加速淘汰。
func pyLocalProxySessionKey(session *pyLocalProxySession) string {
	keys := make([]string, 0, len(session.params))
	for key := range session.params {
		keys = append(keys, key)
	}
	sort.Strings(keys)
	var builder strings.Builder
	builder.WriteString(session.moduleID)
	builder.WriteByte(0)
	builder.WriteString(session.extend)
	builder.WriteByte(0)
	builder.WriteString(session.ext)
	for _, key := range keys {
		builder.WriteByte(0)
		builder.WriteString(key)
		builder.WriteByte('=')
		builder.WriteString(session.params[key])
	}
	return builder.String()
}

// parsePyLocalProxyURL 判断播放地址是否为 TVBox localProxy 形态，
// 是则返回要传给源 localProxy(params) 的参数表。
func parsePyLocalProxyURL(raw string) (map[string]string, bool) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return nil, false
	}
	lower := strings.ToLower(raw)
	if strings.HasPrefix(lower, "proxy://") {
		// proxy://do=py&url=... 或 proxy:///proxy?do=py&...
		rest := raw[len("proxy://"):]
		query := rest
		if cut := strings.Index(rest, "?"); cut >= 0 {
			query = rest[cut+1:]
		}
		params, err := url.ParseQuery(query)
		if err != nil || len(params) == 0 {
			return nil, false
		}
		return flattenPyProxyParams(params), true
	}
	parsed, err := url.Parse(raw)
	if err != nil || (parsed.Scheme != "http" && parsed.Scheme != "https") {
		return nil, false
	}
	host := strings.ToLower(parsed.Hostname())
	if host != "127.0.0.1" && host != "localhost" && host != "::1" {
		return nil, false
	}
	// TVBox 惯例路径 /proxy 且带 do 参数（do=py/js/...）。
	// 本机其它服务（如红果 8780、流服务随机端口）路径不同，
	// 不会被误认；9978 是 FongMi 固定端口，无 do 也认。
	isProxyPath := parsed.Path == "/proxy" || strings.HasSuffix(parsed.Path, "/proxy")
	if !isProxyPath {
		return nil, false
	}
	params := parsed.Query()
	if params.Get("do") == "" && parsed.Port() != "9978" {
		return nil, false
	}
	return flattenPyProxyParams(params), true
}

func flattenPyProxyParams(values url.Values) map[string]string {
	params := make(map[string]string, len(values))
	for key, list := range values {
		if len(list) > 0 {
			params[key] = list[0]
		}
	}
	return params
}

// pyLocalProxyExtension 按内层地址猜扩展名，让流服务/播放器
// 能按 .m3u8/.mp4 识别类型；猜不出按 m3u8（localProxy 最
// 常见用途是解密列表）。
func pyLocalProxyExtension(params map[string]string) string {
	for _, key := range []string{"url", "path", "u"} {
		inner := params[key]
		if inner == "" {
			continue
		}
		if decoded, err := url.QueryUnescape(inner); err == nil {
			inner = decoded
		}
		if parsed, err := url.Parse(inner); err == nil {
			switch ext := strings.ToLower(path.Ext(parsed.Path)); ext {
			case ".m3u8", ".mp4", ".flv", ".ts", ".mkv", ".mov", ".mp3", ".m4a", ".aac",
				".jpg", ".jpeg", ".png", ".webp", ".gif", ".avif", ".heic", ".heif", ".bmp":
				return ext
			}
		}
	}
	return ".m3u8"
}

func (session *pyLocalProxySession) extension() string {
	if session.ext != "" {
		return session.ext
	}
	return pyLocalProxyExtension(session.params)
}

// register 登记一个 localProxy 会话并返回改写后的本机地址。
func (server *pyLocalProxyServer) register(session *pyLocalProxySession) (string, error) {
	server.mu.Lock()
	defer server.mu.Unlock()
	if server.origin == "" {
		listener, err := net.Listen("tcp4", "127.0.0.1:0")
		if err != nil {
			return "", fmt.Errorf("无法开启 PY 本地代理服务：%w", err)
		}
		httpServer := &http.Server{
			Handler:           http.HandlerFunc(server.serve),
			ReadHeaderTimeout: 5 * time.Second,
			IdleTimeout:       60 * time.Second,
			MaxHeaderBytes:    16384,
		}
		server.origin = "http://" + listener.Addr().String()
		go func() { _ = httpServer.Serve(listener) }()
	}
	now := time.Now()
	session.key = pyLocalProxySessionKey(session)
	if token, found := server.byKey[session.key]; found {
		if old := server.sessions[token]; old != nil &&
			now.Sub(old.created) <= pyLocalProxyTTL {
			old.created = now
			return server.origin + "/pyproxy/" + token +
				old.extension(), nil
		}
		delete(server.byKey, session.key)
	}
	for token, old := range server.sessions {
		if now.Sub(old.created) > pyLocalProxyTTL {
			delete(server.sessions, token)
			delete(server.byKey, old.key)
		}
	}
	if len(server.sessions) >= pyLocalProxyMaxSessions {
		tokens := make([]string, 0, len(server.sessions))
		for token := range server.sessions {
			tokens = append(tokens, token)
		}
		sort.Slice(tokens, func(i, j int) bool {
			return server.sessions[tokens[i]].created.Before(server.sessions[tokens[j]].created)
		})
		for _, token := range tokens[:len(server.sessions)-pyLocalProxyMaxSessions+1] {
			delete(server.byKey, server.sessions[token].key)
			delete(server.sessions, token)
		}
	}
	tokenBytes := make([]byte, 18)
	if _, err := rand.Read(tokenBytes); err != nil {
		return "", err
	}
	token := hex.EncodeToString(tokenBytes)
	session.created = now
	server.sessions[token] = session
	server.byKey[session.key] = token
	return server.origin + "/pyproxy/" + token + session.extension(), nil
}

// rewritePlayerResult 拦截 playerContent 结果：url（或
// [名称, url] 数组形态）为 localProxy 形态时改写为本机代理
// 地址。非代理地址原样返回。
func rewritePyLocalProxyPlayerResult(moduleID string, code []byte, extend string, result json.RawMessage) json.RawMessage {
	var object map[string]json.RawMessage
	if err := json.Unmarshal(result, &object); err != nil {
		return result
	}
	rawURL, found := object["url"]
	if !found {
		return result
	}
	rewrite := func(candidate string) (string, bool) {
		params, isProxy := parsePyLocalProxyURL(candidate)
		if !isProxy {
			return candidate, false
		}
		address, err := pyLocalProxy.register(&pyLocalProxySession{
			moduleID: moduleID, code: code, extend: extend, params: params,
		})
		if err != nil {
			return candidate, false
		}
		return address, true
	}
	var single string
	if err := json.Unmarshal(rawURL, &single); err == nil {
		if address, changed := rewrite(single); changed {
			object["url"], _ = json.Marshal(address)
			if encoded, err := json.Marshal(object); err == nil {
				return encoded
			}
		}
		return result
	}
	var list []json.RawMessage
	if err := json.Unmarshal(rawURL, &list); err == nil && len(list) > 0 {
		changed := false
		for index, item := range list {
			var text string
			if err := json.Unmarshal(item, &text); err != nil {
				continue
			}
			if address, ok := rewrite(text); ok {
				list[index], _ = json.Marshal(address)
				changed = true
			}
		}
		if changed {
			object["url"], _ = json.Marshal(list)
			if encoded, err := json.Marshal(object); err == nil {
				return encoded
			}
		}
	}
	return result
}

// pyCoverFields 是 PY 源结果里可能装封面地址的字段名。
// 有些源封面本身加密/需带登录态，vod_pic 直接给
// localProxy 地址（127.0.0.1:9978/proxy?do=py&url=...），
// 靠宿主转调源 localProxy 解密出图（映匣/FongMi 在 9978
// 提供服务）。此前只改写 playerContent 的播放地址，封面
// 地址原样交给封面下载、连 9978 无人监听必失败，整源
// 无封面（lei 2026-12-31）。这里把列表/详情/搜索结果
// 里封面字段的 localProxy 形态同样改写到本机代理。
var pyCoverFields = map[string]bool{
	"vod_pic": true, "vod_pic_thumb": true, "vod_pic_slide": true,
	"pic": true, "cover": true, "coverUrl": true, "cover_url": true,
	"poster": true, "image": true, "img": true, "thumb": true,
	"thumbnail": true, "picUrl": true, "pic_url": true,
}

// rewritePyLocalProxyCovers 递归改写结果 JSON 中封面字段的
// localProxy 地址。无改动时原样返回，避免无谓重编码。
func rewritePyLocalProxyCovers(moduleID string, code []byte, extend string, result json.RawMessage) json.RawMessage {
	var root any
	if err := json.Unmarshal(result, &root); err != nil {
		return result
	}
	changed := false
	var walk func(node any)
	walk = func(node any) {
		switch value := node.(type) {
		case map[string]any:
			for key, item := range value {
				text, isText := item.(string)
				if isText && pyCoverFields[key] {
					params, isProxy := parsePyLocalProxyURL(text)
					if !isProxy {
						continue
					}
					ext := pyLocalProxyExtension(params)
					if ext == ".m3u8" {
						// 内层无图片后缀：封面默认 .jpg，
						// 免得封面管线按列表类型处理。
						ext = ".jpg"
					}
					address, err := pyLocalProxy.register(&pyLocalProxySession{
						moduleID: moduleID, code: code, extend: extend,
						params: params, ext: ext,
					})
					if err == nil {
						value[key] = address
						changed = true
					}
					continue
				}
				walk(item)
			}
		case []any:
			for _, item := range value {
				walk(item)
			}
		}
	}
	walk(root)
	if !changed {
		return result
	}
	if encoded, err := json.Marshal(root); err == nil {
		return encoded
	}
	return result
}

// pyLocalProxyResponse 是引导层归一化后的 localProxy 返回
// （见 module_py_bootstrap.go 的 _normalize_local_proxy）。
type pyLocalProxyResponse struct {
	Code    int               `json:"code"`
	Mime    string            `json:"mime"`
	BodyB64 string            `json:"bodyB64"`
	Headers map[string]string `json:"headers"`
}

func (server *pyLocalProxyServer) serve(writer http.ResponseWriter, request *http.Request) {
	if request.Method != http.MethodGet && request.Method != http.MethodHead {
		writer.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	name := strings.TrimPrefix(request.URL.Path, "/pyproxy/")
	token := strings.TrimSuffix(name, path.Ext(name))
	server.mu.Lock()
	session := server.sessions[token]
	if session != nil {
		session.created = time.Now()
	}
	server.mu.Unlock()
	if session == nil {
		http.Error(writer, "PY 本地代理会话已过期，请重新打开播放", http.StatusGone)
		return
	}
	params := make(map[string]string, len(session.params))
	for key, value := range session.params {
		params[key] = value
	}
	// 播放器追加的 query（如 Range 替代参数）透传给源。
	for key, list := range request.URL.Query() {
		if len(list) > 0 {
			params[key] = list[0]
		}
	}
	arg, _ := json.Marshal(params)
	ctx, cancel := context.WithTimeout(request.Context(), 55*time.Second)
	defer cancel()
	raw, err := pyRuntimeCall(ctx, session.moduleID, session.code, pyCallRequest{
		Code:   base64.StdEncoding.EncodeToString(session.code),
		Extend: session.extend,
		Method: "localProxy",
		Args:   []json.RawMessage{arg},
	})
	if err != nil {
		http.Error(writer, err.Error(), http.StatusBadGateway)
		return
	}
	var response pyLocalProxyResponse
	if err := json.Unmarshal(raw, &response); err != nil {
		http.Error(writer, "PY localProxy 返回无效", http.StatusBadGateway)
		return
	}
	body, err := base64.StdEncoding.DecodeString(response.BodyB64)
	if err != nil || len(body) > pyLocalProxyMaxBody {
		http.Error(writer, "PY localProxy 返回内容过大或无效", http.StatusBadGateway)
		return
	}
	mime := strings.TrimSpace(response.Mime)
	isPlaylist := strings.Contains(strings.ToLower(mime), "mpegurl") ||
		strings.HasPrefix(strings.TrimSpace(strings.TrimPrefix(string(body), "\ufeff")), "#EXTM3U")
	if isPlaylist && response.Code >= 200 && response.Code < 300 {
		body = []byte(server.rewritePlaylist(session, string(body)))
		if mime == "" {
			mime = "application/vnd.apple.mpegurl"
		}
	}
	for key, value := range response.Headers {
		switch strings.ToLower(key) {
		case "content-length", "transfer-encoding", "connection", "content-encoding":
			continue
		}
		writer.Header().Set(key, value)
	}
	if mime != "" {
		writer.Header().Set("Content-Type", mime)
	}
	writer.Header().Set("Cache-Control", "no-store")
	writer.Header().Set("Content-Length", strconv.Itoa(len(body)))
	code := response.Code
	if code < 100 || code > 599 {
		code = http.StatusBadGateway
	}
	writer.WriteHeader(code)
	if request.Method == http.MethodGet {
		_, _ = writer.Write(body)
	}
}

var pyLocalProxyURIAttr = regexp.MustCompile(`URI="([^"]+)"`)

// rewritePlaylist 改写 localProxy 返回的 m3u8：其中的
// localProxy 形态地址（分片/密钥也走代理的源）逐个登记改写；
// 相对地址按原始列表地址（params["url"]）解析为绝对地址，
// 否则播放器会相对本机代理地址解析而 404。
func (server *pyLocalProxyServer) rewritePlaylist(session *pyLocalProxySession, body string) string {
	var base *url.URL
	if inner := session.params["url"]; inner != "" {
		if decoded, err := url.QueryUnescape(inner); err == nil {
			inner = decoded
		}
		if parsed, err := url.Parse(inner); err == nil &&
			(parsed.Scheme == "http" || parsed.Scheme == "https") {
			base = parsed
		}
	}
	rewrite := func(reference string) string {
		reference = strings.TrimSpace(reference)
		if reference == "" || strings.HasPrefix(reference, "data:") {
			return reference
		}
		if params, isProxy := parsePyLocalProxyURL(reference); isProxy {
			address, err := server.register(&pyLocalProxySession{
				moduleID: session.moduleID, code: session.code,
				extend: session.extend, params: params,
			})
			if err == nil {
				return address
			}
			return reference
		}
		if base != nil {
			if relative, err := url.Parse(reference); err == nil && !relative.IsAbs() {
				return base.ResolveReference(relative).String()
			}
		}
		return reference
	}
	lines := strings.Split(strings.ReplaceAll(body, "\r\n", "\n"), "\n")
	for index, line := range lines {
		text := strings.TrimSpace(line)
		if text == "" {
			continue
		}
		if strings.HasPrefix(text, "#") {
			if strings.Contains(text, "URI=") {
				lines[index] = pyLocalProxyURIAttr.ReplaceAllStringFunc(line, func(match string) string {
					reference := pyLocalProxyURIAttr.FindStringSubmatch(match)[1]
					return `URI="` + rewrite(reference) + `"`
				})
			}
			continue
		}
		lines[index] = rewrite(text)
	}
	return strings.Join(lines, "\n")
}
