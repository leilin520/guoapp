package core

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"sync"
)

// 内置站源：红果短剧（从映果插件版移植）。
// 数据链路（自研优先，lvguo 只补官网拿不到的部分）：
//   - 分类列表：红果官网 hongguoduanju.com/category/{route}
//     的 SSR 数据（window._ROUTER_DATA 的 recommendList），
//     无需签名。
//   - 详情：官网 SSR 与 lvguo-core 并行拉取后合并——元数据
//     （标题/简介/总集数/封面）以官网为准，分集取更完整
//     的一份（官网只有免费试看集，完整分集靠核心）。
//   - 搜索 / 完整分集 / 取流：lvguo-core（GPL-3.0，CI 拉取
//     构建并静态链接进核心，见 scripts/build_lvguo.py 与
//     docs/hongguo.md）经 C ABI 调用 search/detail/play；
//     播放地址是核心在 127.0.0.1 上提供的解密媒体流。
//     官网搜索接口有反爬拦截（实测 444），只能作兜底；
//     完整分集与取流需要官方 App 接口签名 + 媒体解密，
//     暂无可靠自研替代，脱离评估见 docs/hongguo.md。
//   - 核心不可用（未链接 lvguo 的构建）时搜索回退官网公开
//     搜索接口，详情回退官网 SSR（只有免费试看集，标记
//     VIP 以示不完整），取流明确报错。
//   - 封面：所有入口（分类/搜索/详情/存量收藏）统一规范化
//     为同一无签名稳定 URL（hongguoCanonicalCover），详情
//     刷新不再换 URL，封面缓存身份不变、进详情不闪。
//
// 默认启用，可在模块源「内置」区停用（卸载），停用后
// 「内置」区可重新加入；与插件版行为一致。

const (
	hongguoID          = "hongguo"
	hongguoName        = "红果短剧"
	hongguoVersion     = "1.0.0"
	hongguoDescription = "内置短剧站源：红果短剧官方分类、搜索与完整分集，本地核心取流播放与下载"
	hongguoHost        = "https://hongguoduanju.com"
	hongguoUserAgent   = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17_5 Mobile/15E148 Safari/604.1"
)

var hongguoCategories = []struct{ id, name, route string }{
	{"human", "真人剧", "real-drama"},
	{"comic", "漫剧", "comic-drama"},
	{"ai", "AI剧", "ai-drama"},
	{"manhua", "漫画", "comic"},
}

func hongguoDescriptor() SourceDescriptor {
	return SourceDescriptor{
		ID:           hongguoID,
		Name:         hongguoName,
		Description:  hongguoDescription,
		BaseURL:      hongguoHost,
		HostSuffixes: []string{"hongguoduanju.com"},
		ValidCategory: func(category string) bool {
			if category == "" {
				return true
			}
			for _, entry := range hongguoCategories {
				if entry.id == category {
					return true
				}
			}
			return false
		},
	}
}

func hongguoModuleInfo() nativeModuleInfo {
	return nativeModuleInfo{
		ID:           hongguoID,
		Name:         hongguoName,
		Version:      hongguoVersion,
		Description:  hongguoDescription,
		API:          moduleAPIVersion,
		Hosts:        []string{"hongguoduanju.com"},
		Capabilities: []string{"search"},
	}
}

func hongguoIndexEntry() moduleIndexEntry {
	return moduleIndexEntry{
		ID:          hongguoID,
		Name:        hongguoName,
		Version:     hongguoVersion,
		Description: hongguoDescription,
		API:         moduleAPIVersion,
		Bundled:     true,
		Category:    "drama",
		Kind:        "video",
	}
}

// registerHongguoLocked 在 loadModules 时调用：未被停用
// 则注册原生 provider（默认启用），停用则注销。
func (d *Downloader) registerHongguoLocked() {
	if d.removedBundledModules()[hongguoID] {
		Unregister(hongguoID)
		delete(loadedModules.ids, hongguoID)
		return
	}
	Replace(hongguoDescriptor(), func(host Host) Provider {
		return &hongguoProvider{host: host, dataDir: d.cfg.dataDir}
	})
	loadedModules.ids[hongguoID] = true
}

type hongguoProvider struct {
	host    Host
	dataDir string
}

func (p *hongguoProvider) Descriptor() SourceDescriptor { return hongguoDescriptor() }

func (p *hongguoProvider) Categories(ctx context.Context, force bool) ([]Category, error) {
	categories := make([]Category, 0, len(hongguoCategories))
	for _, entry := range hongguoCategories {
		categories = append(categories, Category{ID: entry.id, Name: entry.name})
	}
	return categories, nil
}

func (p *hongguoProvider) CatalogPage(ctx context.Context, page int, category string) ([]Drama, bool, error) {
	route := hongguoCategories[0].route
	for _, entry := range hongguoCategories {
		if entry.id == category {
			route = entry.route
			break
		}
	}
	// 官网 ?page=1 会 301，第一页不带 page 参数
	address := hongguoHost + "/category/" + route
	if page > 1 {
		address += "?page=" + strconv.Itoa(page)
	}
	html, err := p.fetchText(ctx, address)
	if err != nil {
		return nil, false, err
	}
	loader := hongguoRouterLoaderData(html)
	if loader == nil {
		return nil, false, errors.New("红果短剧：分类页解析失败，稍后重试")
	}
	for key, value := range loader {
		if !strings.HasPrefix(key, "category_") || key == "category_layout" {
			continue
		}
		list, _ := value["recommendList"].([]any)
		items := []Drama{}
		for _, raw := range list {
			if item, ok := raw.(map[string]any); ok {
				if drama, ok := hongguoParseSeries(item); ok {
					items = append(items, drama)
				}
			}
		}
		if len(items) > 0 {
			return items, len(items) >= 24, nil
		}
	}
	return []Drama{}, false, errors.New("这一分类暂时没有内容")
}

func (p *hongguoProvider) Search(ctx context.Context, page int, query string) ([]Drama, bool, error) {
	word := strings.TrimSpace(query)
	if word == "" {
		return []Drama{}, false, nil
	}
	if items, more, err := p.coreSearch(ctx, word, page); err == nil && len(items) > 0 {
		return items, more, nil
	}
	return p.officialSearch(ctx, word, page)
}

func (p *hongguoProvider) coreSearch(ctx context.Context, keyword string, page int) ([]Drama, bool, error) {
	value, err := hongguoCoreCall(ctx, p.dataDir, "search", map[string]any{"q": keyword, "page": page})
	if err != nil {
		return nil, false, err
	}
	root, _ := value.(map[string]any)
	rawItems, _ := root["items"].([]any)
	if root == nil || rawItems == nil {
		return nil, false, errors.New("红果核心搜索返回格式不正确")
	}
	items := []Drama{}
	for _, raw := range rawItems {
		item, _ := raw.(map[string]any)
		id, title := hongguoString(item["id"]), hongguoString(item["title"])
		if id == "" || title == "" {
			continue
		}
		items = append(items, hongguoDrama(id, title,
			hongguoString(item["cover"]), hongguoString(item["intro"]),
			hongguoInt(item["episodes"]), hongguoString(item["remarks"])))
	}
	more, ok := hongguoBool(root["more"])
	if !ok {
		more = len(items) >= 20
	}
	return items, more, nil
}

func (p *hongguoProvider) officialSearch(ctx context.Context, keyword string, page int) ([]Drama, bool, error) {
	address := hongguoHost + "/api/search/result?query=" + url.QueryEscape(keyword) +
		"&page=" + strconv.Itoa(page)
	body, err := p.fetchText(ctx, address)
	if err != nil {
		return nil, false, err
	}
	var root map[string]any
	if json.Unmarshal([]byte(body), &root) != nil {
		return nil, false, errors.New("红果搜索被拦截或返回异常，稍后重试")
	}
	list, _ := root["searchList"].([]any)
	items := []Drama{}
	for _, raw := range list {
		item, _ := raw.(map[string]any)
		video, _ := item["video_data"].(map[string]any)
		id := hongguoString(video["series_id"])
		if id == "" {
			id = hongguoString(item["keyword"])
		}
		title := hongguoString(item["name"])
		if title == "" {
			title = hongguoString(video["series_title"])
		}
		if id == "" || title == "" {
			continue
		}
		items = append(items, hongguoDrama(id, title,
			hongguoString(video["series_cover"]), hongguoString(video["series_intro"]),
			hongguoInt(video["episode_cnt"]), hongguoString(video["episode_right_text"])))
	}
	return items, len(list) >= 20, nil
}

// Detail 并行拉官网 SSR 与核心详情后合并：元数据以官网
// 为准（自研链路，封面与列表同源同 URL），分集取更完整
// 的一份。任一失败不影响另一份；都失败报官网错误。
func (p *hongguoProvider) Detail(ctx context.Context, sourceID string) (Drama, []Chapter, error) {
	type detailResult struct {
		drama    Drama
		chapters []Chapter
		err      error
	}
	coreCh := make(chan detailResult, 1)
	officialCh := make(chan detailResult, 1)
	go func() {
		drama, chapters, err := p.coreDetail(ctx, sourceID)
		coreCh <- detailResult{drama, chapters, err}
	}()
	go func() {
		drama, chapters, err := p.officialDetail(ctx, sourceID)
		officialCh <- detailResult{drama, chapters, err}
	}()
	core := <-coreCh
	official := <-officialCh
	if official.err != nil && core.err != nil {
		return Drama{}, nil, official.err
	}
	if official.err != nil {
		return core.drama, core.chapters, nil
	}
	if core.err != nil {
		return official.drama, official.chapters, nil
	}
	chapters := official.chapters
	if len(core.chapters) >= len(chapters) {
		chapters = core.chapters
	}
	title := hongguoString(official.drama.Title)
	if title == "" || title == hongguoName {
		if coreTitle := hongguoString(core.drama.Title); coreTitle != "" {
			title = coreTitle
		}
	}
	desc := official.drama.Desc
	if desc == "" {
		desc = core.drama.Desc
	}
	cover := hongguoString(official.drama.Cover)
	if cover == "" {
		cover = hongguoString(core.drama.Cover)
	}
	remark := official.drama.Remark
	if remark == "" {
		remark = core.drama.Remark
	}
	total := max(hongguoTotal(official.drama), hongguoTotal(core.drama), len(chapters))
	drama := hongguoDrama(sourceID, title, cover, desc, total, remark)
	return drama, chapters, nil
}

func (p *hongguoProvider) coreDetail(ctx context.Context, seriesID string) (Drama, []Chapter, error) {
	value, err := hongguoCoreCall(ctx, p.dataDir, "detail", map[string]any{"id": seriesID})
	if err != nil {
		return Drama{}, nil, err
	}
	root, _ := value.(map[string]any)
	detail, _ := root["detail"].(map[string]any)
	if detail == nil {
		return Drama{}, nil, errors.New("红果核心详情返回格式不正确")
	}
	rawEpisodes, _ := detail["episodes"].([]any)
	chapters := []Chapter{}
	for offset, raw := range rawEpisodes {
		item, _ := raw.(map[string]any)
		vid := hongguoString(item["vid"])
		if vid == "" {
			continue
		}
		number := hongguoInt(item["index"])
		if number <= 0 {
			number = offset + 1
		}
		locked, _ := hongguoBool(item["locked"])
		chapters = append(chapters, hongguoChapter(seriesID, vid, number, locked))
	}
	if len(chapters) == 0 {
		return Drama{}, nil, errors.New("红果核心未返回分集")
	}
	total := hongguoInt(detail["count"])
	if total <= 0 {
		total = hongguoInt(detail["episode_count"])
	}
	if total <= 0 {
		total = hongguoInt(detail["episode_cnt"])
	}
	if total <= 0 {
		total = len(chapters)
	}
	id := hongguoString(detail["id"])
	if id == "" {
		id = seriesID
	}
	title := hongguoString(detail["title"])
	if title == "" {
		title = hongguoName
	}
	drama := hongguoDrama(id, title, hongguoString(detail["cover"]),
		hongguoString(detail["intro"]), total, hongguoString(detail["remarks"]))
	return drama, chapters, nil
}

func (p *hongguoProvider) officialDetail(ctx context.Context, seriesID string) (Drama, []Chapter, error) {
	html, err := p.fetchText(ctx, hongguoHost+"/detail?series_id="+url.QueryEscape(seriesID))
	if err != nil {
		return Drama{}, nil, err
	}
	loader := hongguoRouterLoaderData(html)
	if loader == nil {
		return Drama{}, nil, errors.New("红果详情页解析失败，稍后重试")
	}
	for key, value := range loader {
		if !strings.HasPrefix(key, "detail_") || key == "detail_layout" {
			continue
		}
		detail, _ := value["seriesDetail"].(map[string]any)
		if detail == nil {
			continue
		}
		total := hongguoInt(detail["episode_cnt"])
		rawVids, _ := detail["vid_list"].([]any)
		// 官网 SSR 只有免费试看集；标记 VIP 表示分集不完整
		previewLimited := total > len(rawVids)
		chapters := []Chapter{}
		for index, raw := range rawVids {
			vid := hongguoString(raw)
			if vid == "" {
				continue
			}
			chapters = append(chapters, hongguoChapter(seriesID, vid, index+1, previewLimited))
		}
		id := hongguoString(detail["series_id"])
		if id == "" {
			id = seriesID
		}
		title := hongguoString(detail["series_name"])
		if title == "" {
			title = hongguoName
		}
		drama := hongguoDrama(id, title, hongguoString(detail["series_cover"]),
			hongguoString(detail["series_intro"]), total,
			hongguoString(detail["episode_right_text"]))
		return drama, chapters, nil
	}
	return Drama{}, nil, errors.New("红果详情为空，稍后重试")
}

func (p *hongguoProvider) ResolveMedia(ctx context.Context, task Task) (ProviderMedia, error) {
	vid := task.Chapter.VideoURL
	if vid == "" {
		vid = task.Chapter.ID
	}
	// 章节 ID 可能是 hongguo:<series>:<vid> 形态，取最后一段
	if strings.HasPrefix(vid, hongguoID+":") {
		parts := strings.Split(vid, ":")
		vid = parts[len(parts)-1]
	}
	if vid == "" {
		return ProviderMedia{}, errors.New("红果短剧：缺少分集 vid，无法取流")
	}
	quality := "1080p"
	switch task.DownloadQuality {
	case 720:
		quality = "720p"
	case 480:
		quality = "480p"
	}
	hongguoCoreRevive()
	value, err := hongguoCoreCall(ctx, p.dataDir, "play", map[string]any{"vid": vid, "q": quality})
	if err != nil {
		return ProviderMedia{}, err
	}
	root, _ := value.(map[string]any)
	media := hongguoString(root["mediaUrl"])
	if media == "" {
		return ProviderMedia{}, errors.New("红果取流失败，稍后重试")
	}
	return ProviderMedia{URL: media, Quality: task.DownloadQuality}, nil
}

func (p *hongguoProvider) fetchText(ctx context.Context, address string) (string, error) {
	if p.host == nil {
		return "", errors.New("红果短剧：网络层未就绪")
	}
	response, err := p.host.FetchText(ctx, TextRequest{
		URL:       address,
		Referer:   hongguoHost + "/",
		UserAgent: hongguoUserAgent,
	})
	if err != nil {
		return "", err
	}
	if strings.TrimSpace(response.Body) == "" {
		return "", errors.New("红果官网返回为空")
	}
	return response.Body, nil
}

// hongguoCanonicalCover 把红果封面统一成同一无签名稳定
// URL。同一张封面在各入口形态完全不同（2026-12-27 实测
// 同一 series）：分类 SSR 是 p3/p6-novel.byteimg.com/
// novel-pic/<hash>~tplv-shrink:640:0.image（无签名），
// 详情 SSR 是 p3-reading-sign.fqnovelpic.com/novel-pic/
// <hash>~tplv-...-superreso-aifit:1200:0.image?lk3s=..
// &x-expires=..&x-signature=..（签名轮换），核心详情同理
// 带签名。URL 一换，Dart 稳定身份与 Go 封面缓存 key 全
// 变，进详情必然重下封面、先闪占位再淡入。novel-pic 的
// hash 才是封面身份：统一重写为 byteimg 无签名地址
// （shrink:960 实测 200，兼顾列表流量与详情清晰度），
// 列表/搜索/详情/收藏从此同一 URL，缓存全程命中。
func hongguoCanonicalCover(cover string) string {
	trimmed := strings.TrimSpace(cover)
	if trimmed == "" {
		return ""
	}
	if strings.HasPrefix(trimmed, "//") {
		trimmed = "https:" + trimmed
	}
	address, err := url.Parse(trimmed)
	if err != nil || address.Host == "" {
		return trimmed
	}
	if index := strings.Index(address.Path, "/novel-pic/"); index >= 0 {
		rest := address.Path[index+len("/novel-pic/"):]
		if slash := strings.IndexByte(rest, '/'); slash >= 0 {
			rest = rest[:slash]
		}
		if tilde := strings.IndexByte(rest, '~'); tilde >= 0 {
			rest = rest[:tilde]
		}
		for _, suffix := range []string{".image", ".jpg", ".jpeg", ".png", ".webp", ".heic"} {
			rest = strings.TrimSuffix(rest, suffix)
		}
		if hongguoCoverIDValid(rest) {
			return "https://p3-novel.byteimg.com/novel-pic/" + rest +
				"~tplv-shrink:960:0.image"
		}
		return trimmed
	}
	// 非 novel-pic 的字节图床：去掉签名 query 并固定 p3
	// 前缀（p3/p6 轮换同样会换缓存身份）。fqnovelpic 无
	// 签名返回 403（实测），这类保持原样靠签名访问。
	host := strings.ToLower(address.Hostname())
	for _, suffix := range []string{"byteimg.com", "bytecdn.cn", "pstatp.com", "douyinpic.com"} {
		if host == suffix || strings.HasSuffix(host, "."+suffix) {
			address.Scheme = "https"
			address.Host = hongguoStableImageHost(host)
			address.RawQuery = ""
			address.Fragment = ""
			return address.String()
		}
	}
	return trimmed
}

func hongguoCoverIDValid(id string) bool {
	if len(id) < 8 || len(id) > 128 {
		return false
	}
	for _, char := range id {
		if char >= 'a' && char <= 'z' || char >= 'A' && char <= 'Z' ||
			char >= '0' && char <= '9' || char == '-' || char == '_' {
			continue
		}
		return false
	}
	return true
}

var hongguoImageHostPattern = regexp.MustCompile(`^p\d+-`)

func hongguoStableImageHost(host string) string {
	return hongguoImageHostPattern.ReplaceAllString(host, "p3-")
}

// RepairCover 修复存量（收藏/历史里旧签名封面 URL）：
// 封面缓存加载前统一规范化，与新列表同一缓存身份。
// 非红果封面（如发现页豆瓣封面借道本源封面通道）原样返回。
func (p *hongguoProvider) RepairCover(drama LibraryDrama) string {
	return hongguoCanonicalCover(drama.Cover)
}

// CoverReferer：发现页封面借道本源走 Go 封面通道时，
// 按图床域名给对应站点 Referer（豆瓣图床无 Referer
// 返回 418 实测；爱奇艺/B站/猫眼图床不校验，带上更稳）；
// 红果封面给官网 Referer。
func (p *hongguoProvider) CoverReferer(address string) string {
	if parsed, err := url.Parse(address); err == nil {
		host := strings.ToLower(parsed.Hostname())
		switch {
		case host == "doubanio.com" || strings.HasSuffix(host, ".doubanio.com"):
			return "https://movie.douban.com/"
		case host == "iqiyipic.com" || strings.HasSuffix(host, ".iqiyipic.com"):
			return "https://www.iqiyi.com/"
		case host == "hdslb.com" || strings.HasSuffix(host, ".hdslb.com"):
			return "https://www.bilibili.com/"
		case host == "pipi.cn" || strings.HasSuffix(host, ".pipi.cn"):
			return "https://m.maoyan.com/"
		}
	}
	return hongguoHost + "/"
}

func hongguoDrama(seriesID, title, cover, desc string, total int, remark string) Drama {
	cover = hongguoCanonicalCover(cover)
	return Drama{
		ID:           ProviderDramaID(hongguoID, seriesID),
		Source:       hongguoID,
		SourceID:     seriesID,
		Title:        title,
		Name:         title,
		Desc:         desc,
		Intro:        desc,
		Cover:        cover,
		CoverURL:     cover,
		TotalEpisode: total,
		Remark:       remark,
		Category:     "短剧",
	}
}

func hongguoChapter(seriesID, vid string, number int, vip bool) Chapter {
	vertical := true
	return Chapter{
		VIP:            vip,
		ID:             ProviderChapterID(hongguoID, seriesID, vid),
		Source:         hongguoID,
		Title:          fmt.Sprintf("第%d集", number),
		VideoURL:       vid,
		CurrentEpisode: json.RawMessage(strconv.Itoa(number)),
		Vertical:       &vertical,
	}
}

func hongguoTotal(drama Drama) int {
	return hongguoInt(drama.TotalEpisode)
}

func hongguoParseSeries(item map[string]any) (Drama, bool) {
	id := hongguoString(item["series_id"])
	if id == "" {
		id = hongguoString(item["id"])
	}
	if id == "" {
		return Drama{}, false
	}
	title := hongguoString(item["series_name"])
	if title == "" {
		title = hongguoName
	}
	return hongguoDrama(id, title, hongguoString(item["series_cover"]),
		hongguoString(item["series_intro"]), hongguoInt(item["episode_cnt"]),
		hongguoString(item["episode_right_text"])), true
}

var hongguoRouterDataPattern = regexp.MustCompile(`(?s)_ROUTER_DATA\s*=\s*(\{.+?\});`)

func hongguoRouterLoaderData(html string) map[string]map[string]any {
	match := hongguoRouterDataPattern.FindStringSubmatch(html)
	if len(match) < 2 {
		return nil
	}
	var root map[string]any
	if json.Unmarshal([]byte(match[1]), &root) != nil {
		return nil
	}
	loader, _ := root["loaderData"].(map[string]any)
	if loader == nil {
		return nil
	}
	result := map[string]map[string]any{}
	for key, value := range loader {
		if dict, ok := value.(map[string]any); ok {
			result[key] = dict
		}
	}
	return result
}

func hongguoString(value any) string {
	switch typed := value.(type) {
	case string:
		return typed
	case float64:
		return strconv.FormatInt(int64(typed), 10)
	case json.Number:
		return typed.String()
	default:
		return ""
	}
}

func hongguoInt(value any) int {
	switch typed := value.(type) {
	case int:
		return typed
	case float64:
		return int(typed)
	case json.Number:
		number, _ := typed.Int64()
		return int(number)
	case string:
		number, _ := strconv.Atoi(strings.TrimSpace(typed))
		return number
	default:
		return 0
	}
}

func hongguoBool(value any) (bool, bool) {
	switch typed := value.(type) {
	case bool:
		return typed, true
	case float64:
		return typed != 0, true
	case string:
		switch strings.ToLower(strings.TrimSpace(typed)) {
		case "1", "true", "yes":
			return true, true
		case "0", "false", "no":
			return false, true
		}
	}
	return false, false
}

// hongguoCoreMu 串行化 lvguo C ABI 调用（核心是同步接口，
// 与插件版一样不在主线程跑；这里在调用方 goroutine 执行，
// ctx 取消只能在调用前生效）。
var hongguoCoreMu sync.Mutex

func hongguoCoreCall(ctx context.Context, dataDir, action string, params map[string]any) (any, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	hongguoCoreMu.Lock()
	defer hongguoCoreMu.Unlock()
	return lvguoCall(dataDir, action, params)
}
