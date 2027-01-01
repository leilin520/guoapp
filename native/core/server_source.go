package core

// 私有影视服务器源：飞牛影视（fnOS trim.media 原生接口）、
// Jellyfin、Emby。用户在模块页「服务器」标签添加，配置
// （含账号密码）只存本机 dataDir/servers.json（0600），
// 注册为原生 provider，点播分类=媒体库、列表/详情/选集/
// 播放/搜索/封面全部复用现有点播链路；全量备份经
// exportServers/importServers 带走（普通备份不带凭据）。
//
// 飞牛没有公开 API 文档，原生接口为私有协议：
// {根地址}/v/api/v1 业务、/v/api/v2/user/loginByPassword
// 登录（密码 SHA-256），每请求 authx MD5 签名（常量来自
// 影视 Web 前端公开静态资源，随版本可能轮换）+ 登录
// token 放 Authorization。FN ID 远程地址按社区实测的
// https://{fnid}.fnos.net 拼（官方未明文公布该拼法，
// 中继限速时播放可能卡，局域网地址优先推荐）。
// Jellyfin/Emby 同源协议：AuthenticateByName 登录，
// 差异在鉴权头（MediaBrowser Token / X-Emby-Token）
// 与 Emby 的 /emby 路径前缀。

import (
	"bytes"
	"context"
	"crypto/md5"
	"crypto/sha256"
	"crypto/tls"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/rand/v2"
	"net"
	"net/http"
	"net/http/cookiejar"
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
	serverKindFeiniu   = "feiniu"
	serverKindJellyfin = "jellyfin"
	serverKindEmby     = "emby"
	serverFileName     = "servers.json"
	serverPageSize     = 60
)

type serverConfig struct {
	ID         string `json:"id"`
	Kind       string `json:"kind"`
	Name       string `json:"name"`
	Address    string `json:"address"`
	Username   string `json:"username"`
	Password   string `json:"password"`
	AccessCode string `json:"accessCode,omitempty"`
	Enabled    bool   `json:"enabled"`
	Insecure   bool   `json:"insecure,omitempty"`
}

func serverKindLabel(kind string) string {
	switch kind {
	case serverKindFeiniu:
		return "飞牛影视"
	case serverKindJellyfin:
		return "Jellyfin"
	case serverKindEmby:
		return "Emby"
	}
	return "服务器"
}

func (config serverConfig) displayName() string {
	if name := strings.TrimSpace(config.Name); name != "" {
		return name
	}
	return serverKindLabel(config.Kind)
}

// normalizeServerAddress 把用户输入归一成服务根地址：
// 飞牛支持 FN ID（裸 id / fnid:xxx / xxx.fnos.net）、
// 局域网 IP（无端口补 5666）；Jellyfin/Emby 无端口补
// 8096。无协议时局域网按 http、公网域名按 https。
func normalizeServerAddress(kind, raw string) (string, error) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return "", errors.New("请填写服务器地址")
	}
	if kind == serverKindFeiniu {
		lower := strings.ToLower(raw)
		for _, prefix := range []string{"fnid:", "fnid=", "fn-"} {
			if strings.HasPrefix(lower, prefix) {
				raw = strings.TrimSpace(raw[len(prefix):])
				lower = strings.ToLower(raw)
				break
			}
		}
		// 裸 FN ID：无点、无斜杠、无冒号的字母数字串。
		if !strings.ContainsAny(raw, "./:") && len(raw) >= 3 {
			raw = "https://" + raw + ".fnos.net"
		}
	}
	if !strings.Contains(raw, "://") {
		host := raw
		if index := strings.Index(host, "/"); index >= 0 {
			host = host[:index]
		}
		scheme := "https"
		if isPrivateHost(host) {
			scheme = "http"
		}
		raw = scheme + "://" + raw
	}
	parsed, err := url.Parse(raw)
	if err != nil || parsed.Hostname() == "" ||
		(parsed.Scheme != "http" && parsed.Scheme != "https") {
		return "", errors.New("服务器地址无效，请填写如 http://192.168.1.2:5666")
	}
	if parsed.Port() == "" && parsed.Scheme == "http" && isPrivateHost(parsed.Host) {
		port := "8096"
		if kind == serverKindFeiniu {
			port = "5666"
		}
		parsed.Host = net.JoinHostPort(parsed.Hostname(), port)
	}
	parsed.User = nil
	parsed.RawQuery = ""
	parsed.Fragment = ""
	path := strings.TrimRight(parsed.Path, "/")
	if kind == serverKindFeiniu {
		// 飞牛只认根地址，用户带上的 /v 等路径去掉。
		path = ""
	}
	parsed.Path = path
	return strings.TrimRight(parsed.String(), "/"), nil
}

func isPrivateHost(host string) bool {
	name := host
	if h, _, err := net.SplitHostPort(host); err == nil {
		name = h
	}
	name = strings.Trim(strings.ToLower(name), "[]")
	if name == "localhost" || strings.HasSuffix(name, ".local") ||
		!strings.Contains(name, ".") {
		return true
	}
	if ip := net.ParseIP(name); ip != nil {
		return ip.IsPrivate() || ip.IsLoopback() || ip.IsLinkLocalUnicast()
	}
	return false
}

func serverIDFor(config serverConfig) string {
	sum := sha256.Sum256([]byte(config.Kind + "|" + config.Address + "|" + config.Username))
	return "srv-" + hex.EncodeToString(sum[:6])
}

func (d *Downloader) serverFilePath() string {
	return filepath.Join(d.cfg.dataDir, serverFileName)
}

func (d *Downloader) loadServers() []serverConfig {
	raw, err := os.ReadFile(d.serverFilePath())
	if err != nil {
		return nil
	}
	var configs []serverConfig
	if json.Unmarshal(raw, &configs) != nil {
		return nil
	}
	out := configs[:0]
	for _, config := range configs {
		if config.ID != "" && serverKindLabel(config.Kind) != "服务器" {
			out = append(out, config)
		}
	}
	return out
}

func (d *Downloader) saveServers(configs []serverConfig) error {
	raw, err := json.Marshal(configs)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(d.cfg.dataDir, 0o700); err != nil {
		return err
	}
	tmp := d.serverFilePath() + ".tmp"
	if err := os.WriteFile(tmp, raw, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, d.serverFilePath())
}

// registerServersLocked 在 loadModules 时调用（已持
// loadedModules 锁）：启用的服务器注册为原生 provider。
func (d *Downloader) registerServersLocked() {
	for _, config := range d.loadServers() {
		if !config.Enabled {
			continue
		}
		cfg := config
		Replace(serverDescriptor(cfg), func(host Host) Provider {
			return newServerProvider(cfg)
		})
		loadedModules.ids[cfg.ID] = true
	}
}

func serverDescriptor(config serverConfig) SourceDescriptor {
	return SourceDescriptor{
		ID:                config.ID,
		Name:              config.displayName(),
		Description:       serverKindLabel(config.Kind) + "私有影视服务器",
		Group:             "server",
		GroupName:         "服务器",
		AllowEmptyCatalog: true,
		SkipVIPPrompt:     true,
		ConvertedFrom:     "server",
		// 分类即媒体库 id，服务端动态返回，全部放行
		// （长度/字符护栏在 ValidNativeCategory）。
		ValidCategory: func(category string) bool { return true },
	}
}

type serverProvider struct {
	config serverConfig
	client *http.Client

	mu       sync.Mutex
	token    string
	userID   string
	apiBase  string // Emby 实际命中的前缀（/emby 或根）
	accessOK bool
}

func newServerProvider(config serverConfig) *serverProvider {
	jar, _ := cookiejar.New(nil)
	transport := &http.Transport{
		DialContext: (&net.Dialer{Timeout: 10 * time.Second}).DialContext,
	}
	if config.Insecure {
		transport.TLSClientConfig = &tls.Config{InsecureSkipVerify: true} // 用户自选信任自签名 NAS 证书
	}
	return &serverProvider{
		config: config,
		client: &http.Client{Timeout: 30 * time.Second, Jar: jar, Transport: transport},
	}
}

func (p *serverProvider) Descriptor() SourceDescriptor {
	return serverDescriptor(p.config)
}

func (p *serverProvider) drama(id, title, cover, desc string, episodes int, category, score, date string) Drama {
	vip := false
	return Drama{
		ID: ProviderDramaID(p.config.ID, id), Source: p.config.ID, SourceID: id,
		Title: title, Name: title, Desc: desc, Intro: desc,
		Cover: cover, CoverURL: cover, TotalEpisode: episodes,
		Category: category, Score: score, OnlineDate: date, VIP: &vip,
	}
}

func (p *serverProvider) chapter(itemID, episodeID, title string, number int) Chapter {
	return Chapter{
		ID:             ProviderChapterID(p.config.ID, itemID, episodeID),
		Source:         p.config.ID,
		Title:          title,
		CurrentEpisode: json.RawMessage(strconv.Itoa(number)),
	}
}

// ---------- 通用 HTTP ----------

func (p *serverProvider) doJSON(ctx context.Context, method, address string, headers map[string]string, body any) (map[string]any, int, error) {
	var reader io.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			return nil, 0, err
		}
		reader = bytes.NewReader(raw)
	}
	request, err := http.NewRequestWithContext(ctx, method, address, reader)
	if err != nil {
		return nil, 0, err
	}
	request.Header.Set("User-Agent", UserAgent)
	if body != nil {
		request.Header.Set("Content-Type", "application/json")
	}
	for key, value := range headers {
		request.Header.Set(key, value)
	}
	response, err := p.client.Do(request)
	if err != nil {
		return nil, 0, fmt.Errorf("连不上服务器（%s）：%w", p.config.Address, err)
	}
	defer response.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(response.Body, 16<<20))
	if err != nil {
		return nil, response.StatusCode, err
	}
	var decoded map[string]any
	if len(raw) > 0 {
		_ = json.Unmarshal(raw, &decoded)
	}
	return decoded, response.StatusCode, nil
}

func serverJSONString(value any) string {
	switch typed := value.(type) {
	case string:
		return typed
	case float64:
		if typed == float64(int64(typed)) {
			return strconv.FormatInt(int64(typed), 10)
		}
		return strconv.FormatFloat(typed, 'f', -1, 64)
	case bool:
		return strconv.FormatBool(typed)
	}
	return ""
}

func jsonInt(value any) int {
	switch typed := value.(type) {
	case float64:
		return int(typed)
	case string:
		number, _ := strconv.Atoi(strings.TrimSpace(typed))
		return number
	}
	return 0
}

func jsonList(value any) []map[string]any {
	rows, _ := value.([]any)
	out := make([]map[string]any, 0, len(rows))
	for _, row := range rows {
		if item, ok := row.(map[string]any); ok {
			out = append(out, item)
		}
	}
	return out
}

// ---------- Jellyfin / Emby ----------

func (p *serverProvider) mediaBrowserAuth(token string) string {
	prefix := "MediaBrowser"
	if p.config.Kind == serverKindEmby {
		prefix = "Emby"
	}
	parts := []string{
		`Client="Yingguo"`, `Device="Yingguo"`,
		`DeviceId="yingguo-` + p.config.ID + `"`, `Version="1.0"`,
	}
	if token != "" && p.config.Kind == serverKindJellyfin {
		parts = append(parts, `Token="`+token+`"`)
	}
	return prefix + " " + strings.Join(parts, ", ")
}

func (p *serverProvider) authHeaders() map[string]string {
	headers := map[string]string{"Authorization": p.mediaBrowserAuth(p.token)}
	if p.config.Kind == serverKindEmby && p.token != "" {
		headers["X-Emby-Token"] = p.token
	}
	return headers
}

// login 登录并缓存 token/userId；Emby 先试 /emby 前缀、
// 再试根路径，命中的前缀记为 apiBase。
func (p *serverProvider) login(ctx context.Context, force bool) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.token != "" && !force {
		return nil
	}
	if p.config.Kind == serverKindFeiniu {
		return p.feiniuLoginLocked(ctx, force)
	}
	bases := []string{p.config.Address}
	if p.config.Kind == serverKindEmby &&
		!strings.HasSuffix(strings.ToLower(p.config.Address), "/emby") {
		bases = []string{p.config.Address + "/emby", p.config.Address}
	}
	var lastErr error
	for _, base := range bases {
		body := map[string]any{"Username": p.config.Username, "Pw": p.config.Password}
		data, status, err := p.doJSON(ctx, http.MethodPost,
			base+"/Users/AuthenticateByName",
			map[string]string{"Authorization": p.mediaBrowserAuth("")}, body)
		if err != nil {
			lastErr = err
			continue
		}
		if status == http.StatusUnauthorized || status == http.StatusForbidden {
			return errors.New(serverKindLabel(p.config.Kind) + "登录失败：用户名或密码不正确")
		}
		token := serverJSONString(data["AccessToken"])
		user, _ := data["User"].(map[string]any)
		if status != http.StatusOK || token == "" {
			lastErr = fmt.Errorf("%s登录失败（HTTP %d），请检查地址", serverKindLabel(p.config.Kind), status)
			continue
		}
		p.token, p.userID, p.apiBase = token, serverJSONString(user["Id"]), base
		return nil
	}
	if lastErr != nil {
		return lastErr
	}
	return errors.New(serverKindLabel(p.config.Kind) + "登录失败")
}

func (p *serverProvider) api(ctx context.Context, method, path string, query url.Values, body any) (map[string]any, error) {
	if err := p.login(ctx, false); err != nil {
		return nil, err
	}
	for attempt := 0; attempt < 2; attempt++ {
		address := p.apiBase + path
		if len(query) > 0 {
			address += "?" + query.Encode()
		}
		data, status, err := p.doJSON(ctx, method, address, p.authHeaders(), body)
		if err != nil {
			return nil, err
		}
		if status == http.StatusUnauthorized && attempt == 0 {
			if err := p.login(ctx, true); err != nil {
				return nil, err
			}
			continue
		}
		if status < 200 || status >= 300 {
			return nil, fmt.Errorf("%s请求失败（HTTP %d）", serverKindLabel(p.config.Kind), status)
		}
		return data, nil
	}
	return nil, errors.New(serverKindLabel(p.config.Kind) + "登录已失效，请重新保存服务器")
}

func (p *serverProvider) itemCover(item map[string]any) string {
	id := serverJSONString(item["Id"])
	tags, _ := item["ImageTags"].(map[string]any)
	if id == "" || serverJSONString(tags["Primary"]) == "" {
		if primary := serverJSONString(item["PrimaryImageItemId"]); primary != "" {
			id = primary
		} else {
			return ""
		}
	}
	base := p.apiBase
	if base == "" {
		base = p.config.Address
		if p.config.Kind == serverKindEmby &&
			!strings.HasSuffix(strings.ToLower(base), "/emby") {
			base += "/emby"
		}
	}
	return base + "/Items/" + url.PathEscape(id) + "/Images/Primary?maxWidth=600"
}

// CoverHeaders 封面下载时注入鉴权头（封面 URL 本身不带
// token，不进历史/收藏/日志）。飞牛图片还要 authx 签名。
func (p *serverProvider) CoverHeaders(address string) map[string]string {
	parsed, err := url.Parse(address)
	if err != nil {
		return nil
	}
	base, err := url.Parse(p.config.Address)
	if err != nil || !strings.EqualFold(parsed.Host, base.Host) {
		return nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	if err := p.login(ctx, false); err != nil {
		return nil
	}
	if p.config.Kind == serverKindFeiniu {
		return map[string]string{
			"Authorization": p.token,
			"authx":         feiniuSign(parsed.Path, parsed.RawQuery),
			"Cookie":        "Trim-MC-token=" + p.token,
		}
	}
	return p.authHeaders()
}

func (p *serverProvider) jellyfinDrama(item map[string]any) Drama {
	episodes := jsonInt(item["RecursiveItemCount"])
	if episodes == 0 {
		episodes = jsonInt(item["ChildCount"])
	}
	score := ""
	if rating, ok := item["CommunityRating"].(float64); ok && rating > 0 {
		score = strconv.FormatFloat(rating, 'f', 1, 64)
	}
	date := serverJSONString(item["PremiereDate"])
	if len(date) > 10 {
		date = date[:10]
	}
	category := serverJSONString(item["Type"])
	switch category {
	case "Movie":
		category = "电影"
	case "Series":
		category = "剧集"
	}
	return p.drama(serverJSONString(item["Id"]), serverJSONString(item["Name"]),
		p.itemCover(item), serverJSONString(item["Overview"]), episodes,
		category, score, date)
}

func (p *serverProvider) jellyfinCategories(ctx context.Context) ([]Category, error) {
	var data map[string]any
	var err error
	if p.config.Kind == serverKindJellyfin {
		if err := p.login(ctx, false); err != nil {
			return nil, err
		}
		data, err = p.api(ctx, http.MethodGet, "/UserViews",
			url.Values{"userId": {p.userID}}, nil)
	} else {
		if err := p.login(ctx, false); err != nil {
			return nil, err
		}
		data, err = p.api(ctx, http.MethodGet,
			"/Users/"+url.PathEscape(p.userID)+"/Views", nil, nil)
	}
	if err != nil {
		return nil, err
	}
	categories := []Category{}
	for _, view := range jsonList(data["Items"]) {
		collection := serverJSONString(view["CollectionType"])
		if collection == "music" || collection == "livetv" ||
			collection == "books" || collection == "photos" {
			continue
		}
		if id, name := serverJSONString(view["Id"]), serverJSONString(view["Name"]); id != "" && name != "" {
			categories = append(categories, Category{ID: id, Name: name})
		}
	}
	return categories, nil
}

func (p *serverProvider) jellyfinItems(ctx context.Context, query url.Values) ([]Drama, bool, error) {
	if err := p.login(ctx, false); err != nil {
		return nil, false, err
	}
	query.Set("userId", p.userID)
	query.Set("Fields", "Overview,CommunityRating,PremiereDate,ChildCount,RecursiveItemCount")
	var data map[string]any
	var err error
	if p.config.Kind == serverKindJellyfin {
		data, err = p.api(ctx, http.MethodGet, "/Items", query, nil)
	} else {
		data, err = p.api(ctx, http.MethodGet,
			"/Users/"+url.PathEscape(p.userID)+"/Items", query, nil)
	}
	if err != nil {
		return nil, false, err
	}
	items := jsonList(data["Items"])
	dramas := make([]Drama, 0, len(items))
	for _, item := range items {
		if serverJSONString(item["Id"]) != "" && serverJSONString(item["Name"]) != "" {
			dramas = append(dramas, p.jellyfinDrama(item))
		}
	}
	total := jsonInt(data["TotalRecordCount"])
	start := jsonInt(mustAtoi(query.Get("StartIndex")))
	return dramas, total > start+len(items), nil
}

func mustAtoi(text string) any {
	number, _ := strconv.Atoi(text)
	return float64(number)
}

func (p *serverProvider) jellyfinCatalog(ctx context.Context, page int, category string) ([]Drama, bool, error) {
	query := url.Values{
		"Recursive":        {"true"},
		"IncludeItemTypes": {"Movie,Series,Video"},
		"SortBy":           {"DateCreated"},
		"SortOrder":        {"Descending"},
		"StartIndex":       {strconv.Itoa((page - 1) * serverPageSize)},
		"Limit":            {strconv.Itoa(serverPageSize)},
	}
	if category != "" {
		query.Set("ParentId", category)
	}
	return p.jellyfinItems(ctx, query)
}

func (p *serverProvider) jellyfinDetail(ctx context.Context, itemID string) (Drama, []Chapter, error) {
	if err := p.login(ctx, false); err != nil {
		return Drama{}, nil, err
	}
	item, err := p.api(ctx, http.MethodGet,
		"/Users/"+url.PathEscape(p.userID)+"/Items/"+url.PathEscape(itemID), nil, nil)
	if err != nil {
		return Drama{}, nil, err
	}
	drama := p.jellyfinDrama(item)
	if serverJSONString(item["Type"]) != "Series" {
		title := serverJSONString(item["Name"])
		return drama, []Chapter{p.chapter(itemID, itemID, title, 1)}, nil
	}
	data, err := p.api(ctx, http.MethodGet,
		"/Shows/"+url.PathEscape(itemID)+"/Episodes",
		url.Values{"userId": {p.userID}}, nil)
	if err != nil {
		return Drama{}, nil, err
	}
	episodes := jsonList(data["Items"])
	sort.SliceStable(episodes, func(i, j int) bool {
		si, sj := jsonInt(episodes[i]["ParentIndexNumber"]), jsonInt(episodes[j]["ParentIndexNumber"])
		if si != sj {
			return si < sj
		}
		return jsonInt(episodes[i]["IndexNumber"]) < jsonInt(episodes[j]["IndexNumber"])
	})
	chapters := make([]Chapter, 0, len(episodes))
	for index, episode := range episodes {
		episodeID := serverJSONString(episode["Id"])
		if episodeID == "" {
			continue
		}
		season, number := jsonInt(episode["ParentIndexNumber"]), jsonInt(episode["IndexNumber"])
		title := serverJSONString(episode["Name"])
		if season > 0 && number > 0 {
			title = fmt.Sprintf("S%dE%d %s", season, number, title)
		}
		chapters = append(chapters, p.chapter(itemID, episodeID,
			strings.TrimSpace(title), index+1))
	}
	if len(chapters) == 0 {
		return Drama{}, nil, errors.New("该剧在服务器上暂时没有集")
	}
	return drama, chapters, nil
}

func (p *serverProvider) jellyfinResolve(ctx context.Context, episodeID string) (ProviderMedia, error) {
	if err := p.login(ctx, false); err != nil {
		return ProviderMedia{}, err
	}
	data, err := p.api(ctx, http.MethodPost,
		"/Items/"+url.PathEscape(episodeID)+"/PlaybackInfo",
		url.Values{"userId": {p.userID}},
		map[string]any{
			"UserId": p.userID,
			"DeviceProfile": map[string]any{
				"MaxStreamingBitrate": 120000000,
				"DirectPlayProfiles": []map[string]any{
					{"Type": "Video"},
				},
				"TranscodingProfiles": []map[string]any{
					{"Type": "Video", "Container": "ts", "Protocol": "hls",
						"VideoCodec": "h264", "AudioCodec": "aac"},
				},
			},
		})
	if err != nil {
		return ProviderMedia{}, err
	}
	sources := jsonList(data["MediaSources"])
	if len(sources) == 0 {
		return ProviderMedia{}, errors.New("服务器未返回可播放的媒体源")
	}
	session := serverJSONString(data["PlaySessionId"])
	headers := p.authHeaders()
	credentials := &MediaCredentials{
		Origin:  ProviderMediaOrigin(mustParseURL(p.apiBase)),
		Headers: headers,
	}
	var variants []ProviderMedia
	var primary ProviderMedia
	for _, source := range sources {
		sourceID := serverJSONString(source["Id"])
		container := strings.ToLower(serverJSONString(source["Container"]))
		if container == "" {
			container = "mp4"
		}
		// Emby 直接给 DirectStreamUrl/TranscodingUrl；
		// Jellyfin 直链按约定自拼。
		direct := serverJSONString(source["DirectStreamUrl"])
		if direct == "" {
			direct = "/Videos/" + url.PathEscape(episodeID) + "/stream." + container +
				"?Static=true&MediaSourceId=" + url.QueryEscape(sourceID)
			if session != "" {
				direct += "&PlaySessionId=" + url.QueryEscape(session)
			}
		}
		media := ProviderMedia{
			Name: "原画直连", URL: p.absolute(direct),
			Referer: p.apiBase + "/", Credentials: credentials,
		}
		if primary.URL == "" {
			primary = media
		} else {
			variants = append(variants, media)
		}
		if transcoding := serverJSONString(source["TranscodingUrl"]); transcoding != "" {
			variants = append(variants, ProviderMedia{
				Name: "服务器转码", URL: p.absolute(transcoding),
				Referer: p.apiBase + "/", Credentials: credentials,
			})
		}
	}
	primary.Variants = variants
	return primary, nil
}

func mustParseURL(raw string) *url.URL {
	parsed, _ := url.Parse(raw)
	return parsed
}

func (p *serverProvider) absolute(raw string) string {
	if strings.HasPrefix(raw, "http://") || strings.HasPrefix(raw, "https://") {
		return raw
	}
	base := p.apiBase
	if base == "" {
		base = p.config.Address
	}
	// Emby 返回的相对地址已带 /emby 前缀时拼根地址。
	if strings.HasPrefix(raw, "/emby/") &&
		strings.HasSuffix(strings.ToLower(base), "/emby") {
		base = base[:len(base)-len("/emby")]
	}
	return base + "/" + strings.TrimLeft(raw, "/")
}

// ---------- 飞牛影视 ----------

// 飞牛 Web 前端内置签名常量（公开静态资源，非用户凭据）。
const (
	feiniuSignSalt  = "NDzZTVxnRKP8Z0jXg1VAMonaG8akvh"
	feiniuClientKey = "16CCEB3D-AB42-077D-36A1-F355324E4237"
)

func feiniuNonce() string {
	return strconv.Itoa(100000 + rand.IntN(900000))
}

func feiniuSign(path, data string) string {
	nonce := feiniuNonce()
	timestamp := strconv.FormatInt(time.Now().UnixMilli(), 10)
	dataHash := md5.Sum([]byte(data))
	sign := md5.Sum([]byte(strings.Join([]string{
		feiniuSignSalt, path, nonce, timestamp,
		hex.EncodeToString(dataHash[:]), feiniuClientKey,
	}, "_")))
	return "nonce=" + nonce + "&timestamp=" + timestamp +
		"&sign=" + hex.EncodeToString(sign[:])
}

// feiniuSend 发一次原生接口请求；path 含 /v/api/v1 前缀。
func (p *serverProvider) feiniuSend(ctx context.Context, method, path string, query url.Values, body map[string]any, token string) (map[string]any, int, error) {
	if err := p.feiniuAccessCode(ctx); err != nil {
		return nil, 0, err
	}
	rawQuery := ""
	if len(query) > 0 {
		parts := []string{}
		keys := make([]string, 0, len(query))
		for key := range query {
			keys = append(keys, key)
		}
		sort.Strings(keys)
		for _, key := range keys {
			parts = append(parts, key+"="+query.Get(key))
		}
		rawQuery = strings.Join(parts, "&")
	}
	var bodyRaw []byte
	if body != nil {
		payload := map[string]any{}
		for key, value := range body {
			payload[key] = value
		}
		if method != http.MethodGet {
			payload["nonce"] = feiniuNonce()
		}
		var err error
		bodyRaw, err = json.Marshal(payload)
		if err != nil {
			return nil, 0, err
		}
	}
	signData := rawQuery
	if method != http.MethodGet {
		signData = string(bodyRaw)
	}
	address := p.config.Address + path
	if len(query) > 0 {
		address += "?" + query.Encode()
	}
	var reader io.Reader
	if bodyRaw != nil {
		reader = bytes.NewReader(bodyRaw)
	}
	request, err := http.NewRequestWithContext(ctx, method, address, reader)
	if err != nil {
		return nil, 0, err
	}
	request.Header.Set("User-Agent", UserAgent)
	request.Header.Set("X-Trim-Client", "web")
	request.Header.Set("X-Trim-Client-Version", "631")
	request.Header.Set("authx", feiniuSign(path, signData))
	if token != "" {
		request.Header.Set("Authorization", token)
		request.Header.Set("Cookie", "Trim-MC-token="+token)
	}
	if bodyRaw != nil {
		request.Header.Set("Content-Type", "application/json")
	}
	response, err := p.client.Do(request)
	if err != nil {
		return nil, 0, fmt.Errorf("连不上飞牛服务器（%s）：%w", p.config.Address, err)
	}
	defer response.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(response.Body, 16<<20))
	if err != nil {
		return nil, response.StatusCode, err
	}
	var decoded map[string]any
	if json.Unmarshal(raw, &decoded) != nil {
		return nil, response.StatusCode,
			errors.New("飞牛影视接口返回格式异常，请检查地址是否为飞牛 NAS（局域网 http://IP:5666 或 FN ID）")
	}
	return decoded, response.StatusCode, nil
}

func (p *serverProvider) feiniuAccessCode(ctx context.Context) error {
	code := strings.TrimSpace(p.config.AccessCode)
	if code == "" || p.accessOK {
		return nil
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodGet,
		p.config.Address+"/access_code_verify", nil)
	if err != nil {
		return err
	}
	request.Header.Set("x-access-code", base64.StdEncoding.EncodeToString([]byte(code)))
	request.Header.Set("x-access-source", "web")
	response, err := p.client.Do(request)
	if err != nil {
		return fmt.Errorf("飞牛访问码校验失败：%w", err)
	}
	io.Copy(io.Discard, io.LimitReader(response.Body, 64<<10))
	response.Body.Close()
	if response.StatusCode == 401 || response.StatusCode == 403 ||
		response.StatusCode == 429 {
		return errors.New("飞牛访问码错误或已失效")
	}
	if response.StatusCode == 404 || response.StatusCode == 405 {
		legacy, err := http.NewRequestWithContext(ctx, http.MethodGet,
			p.config.Address+"/c/"+url.PathEscape(code), nil)
		if err != nil {
			return err
		}
		legacyResponse, err := p.client.Do(legacy)
		if err != nil {
			return fmt.Errorf("飞牛访问码校验失败：%w", err)
		}
		io.Copy(io.Discard, io.LimitReader(legacyResponse.Body, 64<<10))
		legacyResponse.Body.Close()
		if legacyResponse.StatusCode == 404 {
			return errors.New("飞牛访问码错误或已失效")
		}
	}
	p.accessOK = true
	return nil
}

func (p *serverProvider) feiniuLoginLocked(ctx context.Context, force bool) error {
	if p.token != "" && !force {
		return nil
	}
	if strings.TrimSpace(p.config.Username) == "" || p.config.Password == "" {
		return errors.New("请填写飞牛影视账号与密码（影视账号与 NAS 账号是两套体系）")
	}
	hash := sha256.Sum256([]byte(p.config.Password))
	data, status, err := p.feiniuSend(ctx, http.MethodPost,
		"/v/api/v2/user/loginByPassword", nil,
		map[string]any{
			"username": p.config.Username,
			"password": hex.EncodeToString(hash[:]),
			"app_name": "trimemedia-web",
		}, "")
	if err != nil || status == http.StatusNotFound {
		// 旧版没有 v2 登录接口时回退 v1 明文登录。
		data, status, err = p.feiniuSend(ctx, http.MethodPost,
			"/v/api/v1/login", nil,
			map[string]any{
				"username": p.config.Username,
				"password": p.config.Password,
				"app_name": "trimemedia-web",
			}, "")
		if err != nil {
			return err
		}
	}
	inner, _ := data["data"].(map[string]any)
	token := serverJSONString(inner["token"])
	if jsonInt(data["code"]) != 0 || token == "" {
		message := serverJSONString(data["msg"])
		if message == "" {
			message = "用户名或密码不正确"
		}
		return errors.New("飞牛影视登录失败：" + message)
	}
	p.token = token
	return nil
}

func (p *serverProvider) feiniuAPI(ctx context.Context, method, path string, query url.Values, body map[string]any) (any, error) {
	if err := p.login(ctx, false); err != nil {
		return nil, err
	}
	for attempt := 0; attempt < 2; attempt++ {
		data, status, err := p.feiniuSend(ctx, method, "/v/api/v1"+path, query, body, p.token)
		if err != nil {
			return nil, err
		}
		code := jsonInt(data["code"])
		if code == 0 {
			return data["data"], nil
		}
		if (code == -2 || code == -15 || status == http.StatusUnauthorized) && attempt == 0 {
			if err := p.login(ctx, true); err != nil {
				return nil, err
			}
			continue
		}
		if code == 5000 && strings.Contains(strings.ToLower(serverJSONString(data["msg"])), "invalid sign") && attempt == 0 {
			continue
		}
		message := serverJSONString(data["msg"])
		if message == "" {
			message = fmt.Sprintf("HTTP %d", status)
		}
		return nil, errors.New("飞牛影视请求失败：" + message)
	}
	return nil, errors.New("飞牛影视登录已失效，请重新保存服务器")
}

func (p *serverProvider) feiniuCover(item map[string]any) string {
	poster := serverJSONString(item["poster"])
	if poster == "" {
		poster = serverJSONString(item["posters"])
	}
	if poster == "" {
		if list, ok := item["posters"].([]any); ok && len(list) > 0 {
			poster = serverJSONString(list[0])
		}
	}
	if poster == "" {
		return ""
	}
	if strings.HasPrefix(poster, "http://") || strings.HasPrefix(poster, "https://") {
		return poster
	}
	return p.config.Address + "/v/api/v1/sys/img/" + strings.TrimLeft(poster, "/") + "?w=600"
}

func (p *serverProvider) feiniuDrama(item map[string]any) Drama {
	episodes := jsonInt(item["number_of_episodes"])
	score := serverJSONString(item["vote_average"])
	date := serverJSONString(item["release_date"])
	if date == "" {
		date = serverJSONString(item["air_date"])
	}
	if len(date) > 10 {
		date = date[:10]
	}
	category := serverJSONString(item["ancestor_category"])
	if category == "" {
		switch serverJSONString(item["type"]) {
		case "Movie":
			category = "电影"
		case "TV":
			category = "剧集"
		}
	}
	title := serverJSONString(item["title"])
	if title == "" {
		title = serverJSONString(item["tv_title"])
	}
	return p.drama(serverJSONString(item["guid"]), title, p.feiniuCover(item),
		serverJSONString(item["overview"]), episodes, category, score, date)
}

func (p *serverProvider) feiniuCategories(ctx context.Context) ([]Category, error) {
	data, err := p.feiniuAPI(ctx, http.MethodGet, "/mediadb/list", nil, nil)
	if err != nil {
		data, err = p.feiniuAPI(ctx, http.MethodGet, "/mdb/list", nil, nil)
		if err != nil {
			return nil, err
		}
	}
	categories := []Category{}
	for _, library := range jsonList(data) {
		id := serverJSONString(library["guid"])
		name := serverJSONString(library["name"])
		if name == "" {
			name = serverJSONString(library["title"])
		}
		if id != "" && name != "" {
			categories = append(categories, Category{ID: id, Name: name})
		}
	}
	return categories, nil
}

func (p *serverProvider) feiniuCatalog(ctx context.Context, page int, category string) ([]Drama, bool, error) {
	body := map[string]any{
		"tags":                  map[string]any{"type": []string{"Movie", "TV", "Video"}},
		"sort_type":             "DESC",
		"sort_column":           "create_time",
		"page":                  page,
		"page_size":             serverPageSize,
		"exclude_grouped_video": 1,
	}
	if category != "" {
		body["ancestor_guid"] = category
	}
	data, err := p.feiniuAPI(ctx, http.MethodPost, "/item/list", nil, body)
	if err != nil {
		return nil, false, err
	}
	root, _ := data.(map[string]any)
	items := jsonList(root["list"])
	dramas := make([]Drama, 0, len(items))
	for _, item := range items {
		if serverJSONString(item["guid"]) != "" {
			dramas = append(dramas, p.feiniuDrama(item))
		}
	}
	total := jsonInt(root["total"])
	return dramas, total > page*serverPageSize, nil
}

func (p *serverProvider) feiniuDetail(ctx context.Context, itemID string) (Drama, []Chapter, error) {
	data, err := p.feiniuAPI(ctx, http.MethodGet,
		"/item/"+url.PathEscape(itemID), nil, nil)
	if err != nil {
		return Drama{}, nil, err
	}
	item, _ := data.(map[string]any)
	drama := p.feiniuDrama(item)
	if serverJSONString(item["type"]) != "TV" {
		return drama, []Chapter{p.chapter(itemID, itemID, drama.Title, 1)}, nil
	}
	// 剧集：季列表 → 每季集列表；接口形状随版本略有
	// 差异，失败时回退 item/list 按 parent_guid 拉集。
	var chapters []Chapter
	if seasonsData, err := p.feiniuAPI(ctx, http.MethodGet,
		"/season/list/"+url.PathEscape(itemID), nil, nil); err == nil {
		for _, season := range jsonList(seasonsData) {
			seasonID := serverJSONString(season["guid"])
			if seasonID == "" {
				continue
			}
			episodesData, err := p.feiniuAPI(ctx, http.MethodGet,
				"/episode/list/"+url.PathEscape(seasonID), nil, nil)
			if err != nil {
				continue
			}
			for _, episode := range jsonList(episodesData) {
				episodeID := serverJSONString(episode["guid"])
				if episodeID == "" {
					continue
				}
				seasonNumber := jsonInt(episode["season_number"])
				number := jsonInt(episode["episode_number"])
				title := serverJSONString(episode["title"])
				if seasonNumber > 0 && number > 0 {
					title = fmt.Sprintf("S%dE%d %s", seasonNumber, number, title)
				}
				chapters = append(chapters, p.chapter(itemID, episodeID,
					strings.TrimSpace(title), len(chapters)+1))
			}
		}
	}
	if len(chapters) == 0 {
		listData, err := p.feiniuAPI(ctx, http.MethodPost, "/item/list", nil,
			map[string]any{
				"parent_guid": itemID,
				"tags":        map[string]any{"type": []string{"Episode"}},
				"sort_type":   "ASC",
				"sort_column": "episode_number",
				"page":        1,
				"page_size":   500,
			})
		if err == nil {
			root, _ := listData.(map[string]any)
			for _, episode := range jsonList(root["list"]) {
				episodeID := serverJSONString(episode["guid"])
				if episodeID != "" {
					chapters = append(chapters, p.chapter(itemID, episodeID,
						serverJSONString(episode["title"]), len(chapters)+1))
				}
			}
		}
	}
	if len(chapters) == 0 {
		return Drama{}, nil, errors.New("该剧在飞牛上暂时没有集（或影视版本接口不兼容）")
	}
	return drama, chapters, nil
}

func (p *serverProvider) feiniuResolve(ctx context.Context, episodeID string) (ProviderMedia, error) {
	data, err := p.feiniuAPI(ctx, http.MethodPost, "/play/info", nil,
		map[string]any{"item_guid": episodeID})
	if err != nil {
		return ProviderMedia{}, err
	}
	info, _ := data.(map[string]any)
	mediaGUID := serverJSONString(info["media_guid"])
	if mediaGUID == "" {
		return ProviderMedia{}, errors.New("飞牛未返回可播放的媒体文件")
	}
	credentials := &MediaCredentials{
		Origin: ProviderMediaOrigin(mustParseURL(p.config.Address)),
		Cookie: "Trim-MC-token=" + p.token,
		Headers: map[string]string{
			"Authorization": p.token,
			"authx": feiniuSign("/v/api/v1/media/range/"+mediaGUID, ""),
		},
	}
	primary := ProviderMedia{
		Name:        "原画直连",
		URL:         p.config.Address + "/v/api/v1/media/range/" + url.PathEscape(mediaGUID),
		Referer:     p.config.Address + "/v/",
		Credentials: credentials,
	}
	// 申请流拿直链清晰度（STRM/云盘直连等）；失败不
	// 影响本地文件 range 直连。
	identity := md5.Sum([]byte(p.config.ID))
	if streamData, err := p.feiniuAPI(ctx, http.MethodPost, "/stream", nil,
		map[string]any{
			"media_guid": mediaGUID,
			"ip":         hex.EncodeToString(identity[:]),
			"level":      1,
			"header":     map[string]any{"User-Agent": []string{UserAgent}},
		}); err == nil {
		stream, _ := streamData.(map[string]any)
		for _, quality := range jsonList(stream["direct_link_qualities"]) {
			address := serverJSONString(quality["url"])
			if address == "" {
				continue
			}
			name := serverJSONString(quality["resolution"])
			if name == "" {
				name = "直链"
			}
			primary.Variants = append(primary.Variants, ProviderMedia{
				Name: name, URL: p.absoluteFeiniu(address),
				Referer: p.config.Address + "/v/", Credentials: credentials,
			})
		}
	}
	return primary, nil
}

func (p *serverProvider) absoluteFeiniu(raw string) string {
	if strings.HasPrefix(raw, "http://") || strings.HasPrefix(raw, "https://") {
		return raw
	}
	return p.config.Address + "/" + strings.TrimLeft(raw, "/")
}

// ---------- Provider 接口 ----------

func (p *serverProvider) Categories(ctx context.Context, force bool) ([]Category, error) {
	if p.config.Kind == serverKindFeiniu {
		return p.feiniuCategories(ctx)
	}
	return p.jellyfinCategories(ctx)
}

func (p *serverProvider) CatalogPage(ctx context.Context, page int, category string) ([]Drama, bool, error) {
	if page < 1 {
		page = 1
	}
	if p.config.Kind == serverKindFeiniu {
		return p.feiniuCatalog(ctx, page, category)
	}
	return p.jellyfinCatalog(ctx, page, category)
}

func (p *serverProvider) Search(ctx context.Context, page int, query string) ([]Drama, bool, error) {
	word := strings.TrimSpace(query)
	if word == "" {
		return []Drama{}, false, nil
	}
	if p.config.Kind == serverKindFeiniu {
		data, err := p.feiniuAPI(ctx, http.MethodGet, "/search/list",
			url.Values{"q": {word}}, nil)
		if err != nil {
			return nil, false, err
		}
		dramas := []Drama{}
		rows := jsonList(data)
		if root, ok := data.(map[string]any); ok {
			rows = jsonList(root["list"])
		}
		for _, item := range rows {
			if serverJSONString(item["guid"]) != "" {
				dramas = append(dramas, p.feiniuDrama(item))
			}
		}
		return dramas, false, nil
	}
	return p.jellyfinItems(ctx, url.Values{
		"Recursive":        {"true"},
		"IncludeItemTypes": {"Movie,Series,Video"},
		"SearchTerm":       {word},
		"StartIndex":       {strconv.Itoa((page - 1) * serverPageSize)},
		"Limit":            {strconv.Itoa(serverPageSize)},
	})
}

func (p *serverProvider) Detail(ctx context.Context, sourceID string) (Drama, []Chapter, error) {
	if p.config.Kind == serverKindFeiniu {
		return p.feiniuDetail(ctx, sourceID)
	}
	return p.jellyfinDetail(ctx, sourceID)
}

func (p *serverProvider) ResolveMedia(ctx context.Context, task Task) (ProviderMedia, error) {
	episodeID := task.Chapter.ID
	if _, rest, ok := strings.Cut(episodeID, ":"); ok {
		if _, episode, ok := strings.Cut(rest, ":"); ok && episode != "" {
			episodeID = episode
		}
	}
	if episodeID == "" {
		return ProviderMedia{}, errors.New("分集信息无效")
	}
	if p.config.Kind == serverKindFeiniu {
		return p.feiniuResolve(ctx, episodeID)
	}
	return p.jellyfinResolve(ctx, episodeID)
}

// ---------- bridge 动作 ----------

func (engine *nativeEngine) serverList() map[string]any {
	configs := engine.downloader.loadServers()
	rows := make([]map[string]any, 0, len(configs))
	for _, config := range configs {
		// 列表不回密码明文（编辑时留空表示不改）。
		rows = append(rows, map[string]any{
			"id": config.ID, "kind": config.Kind, "name": config.Name,
			"address": config.Address, "username": config.Username,
			"hasPassword": config.Password != "",
			"hasAccessCode": config.AccessCode != "",
			"enabled": config.Enabled, "insecure": config.Insecure,
		})
	}
	return map[string]any{"servers": rows, "sources": engine.sourceList()}
}

func parseServerConfig(raw json.RawMessage) (serverConfig, error) {
	var config serverConfig
	if err := json.Unmarshal(raw, &config); err != nil {
		return config, errors.New("服务器配置无效")
	}
	config.Kind = strings.ToLower(strings.TrimSpace(config.Kind))
	if serverKindLabel(config.Kind) == "服务器" {
		return config, errors.New("请选择服务器类型（飞牛影视/Jellyfin/Emby）")
	}
	address, err := normalizeServerAddress(config.Kind, config.Address)
	if err != nil {
		return config, err
	}
	config.Address = address
	config.Name = strings.TrimSpace(config.Name)
	config.Username = strings.TrimSpace(config.Username)
	if config.Username == "" {
		return config, errors.New("请填写登录用户名")
	}
	if config.ID == "" {
		config.ID = serverIDFor(config)
	}
	return config, nil
}

// saveServer 保存（新增/编辑）并先登录验证，验证通过
// 才落盘注册；编辑时密码留空保留原密码。
func (engine *nativeEngine) saveServer(ctx context.Context, raw json.RawMessage) (map[string]any, error) {
	config, err := parseServerConfig(raw)
	if err != nil {
		return nil, err
	}
	d := engine.downloader
	configs := d.loadServers()
	existing := -1
	for index, old := range configs {
		if old.ID == config.ID {
			existing = index
			if config.Password == "" {
				config.Password = old.Password
			}
			if config.AccessCode == "" {
				config.AccessCode = old.AccessCode
			}
		}
	}
	if config.Password == "" {
		return nil, errors.New("请填写登录密码")
	}
	provider := newServerProvider(config)
	var libraries []Category
	var libraryErr error
	// 停用已有服务器不要求服务器在线；新增/编辑启用时
	// 才登录验证，验证通过才落盘。
	if config.Enabled || existing < 0 {
		if err := provider.login(ctx, true); err != nil {
			return nil, err
		}
		// 登录成功顺手拉媒体库数，地址对但库为空也如实提示。
		libraries, libraryErr = provider.Categories(ctx, true)
	}
	if existing >= 0 {
		configs[existing] = config
	} else {
		configs = append(configs, config)
	}
	if err := d.saveServers(configs); err != nil {
		return nil, err
	}
	loadedModules.Lock()
	if config.Enabled {
		Replace(serverDescriptor(config), func(host Host) Provider {
			return newServerProvider(config)
		})
		loadedModules.ids[config.ID] = true
	} else {
		Unregister(config.ID)
		delete(loadedModules.ids, config.ID)
	}
	loadedModules.Unlock()
	result := engine.serverList()
	result["id"] = config.ID
	result["libraries"] = len(libraries)
	if libraryErr != nil {
		result["warning"] = "登录成功，但媒体库读取失败：" + libraryErr.Error()
	}
	return result, nil
}

func (engine *nativeEngine) deleteServer(id string) (map[string]any, error) {
	d := engine.downloader
	configs := d.loadServers()
	kept := configs[:0]
	for _, config := range configs {
		if config.ID != id {
			kept = append(kept, config)
		}
	}
	if err := d.saveServers(kept); err != nil {
		return nil, err
	}
	loadedModules.Lock()
	Unregister(id)
	delete(loadedModules.ids, id)
	loadedModules.Unlock()
	return engine.serverList(), nil
}

// exportServers 全量备份带服务器配置（含凭据，与模块
// 本体同档；普通备份不调用）。
func (engine *nativeEngine) exportServers() map[string]any {
	return map[string]any{"servers": engine.downloader.loadServers()}
}

func (engine *nativeEngine) importServers(raw json.RawMessage) (map[string]any, error) {
	var configs []serverConfig
	if err := json.Unmarshal(raw, &configs); err != nil {
		return nil, errors.New("备份里的服务器配置无效")
	}
	d := engine.downloader
	old := d.loadServers()
	cleaned := make([]serverConfig, 0, len(configs))
	for _, config := range configs {
		parsed, err := parseServerConfig(mustJSON(config))
		if err != nil {
			continue
		}
		parsed.Password = config.Password
		parsed.AccessCode = config.AccessCode
		parsed.Enabled = config.Enabled
		parsed.Insecure = config.Insecure
		cleaned = append(cleaned, parsed)
	}
	if err := d.saveServers(cleaned); err != nil {
		return nil, err
	}
	loadedModules.Lock()
	keep := map[string]bool{}
	for _, config := range cleaned {
		if config.Enabled {
			cfg := config
			keep[cfg.ID] = true
			Replace(serverDescriptor(cfg), func(host Host) Provider {
				return newServerProvider(cfg)
			})
			loadedModules.ids[cfg.ID] = true
		}
	}
	for _, config := range old {
		if !keep[config.ID] {
			Unregister(config.ID)
			delete(loadedModules.ids, config.ID)
		}
	}
	loadedModules.Unlock()
	return engine.serverList(), nil
}

func mustJSON(value any) json.RawMessage {
	raw, _ := json.Marshal(value)
	return raw
}
