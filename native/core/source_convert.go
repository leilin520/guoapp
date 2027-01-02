package core

// JS/CMS 源转换安装：把非 zip 的手动安装输入（JS 爬虫源、DRpy 规则、
// MacCMS 配置/接口、TVBox 配置 JSON）转换成标准 guo 模块 zip，
// 再走原有 prepare/install 流程（确认弹窗、动态域名警告、覆盖安装）。
//
// 安全边界：转换模块一律 api 2 + dynamicHosts script 模式（最多 8 个、
// 含子域名、允许 HTTP），运行时请求前由 wrapper 注册域名，宿主仍做
// 公网域名校验与公网 IP 直连校验；源码里提取的静态 hosts 会排除
// 私网/回环/保留后缀，安装确认弹窗会展示静态域名与动态域名警告。

import (
	"archive/zip"
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"net/url"
	"path"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/dop251/goja"
	"golang.org/x/net/idna"
	"golang.org/x/net/publicsuffix"
)

// cmsBatchMaxSites 是一次订阅导入最多安装的站点数（CMS/JS/PY
// 合计），防超大订阅把模块列表刷爆；正常订阅远低于此。
const cmsBatchMaxSites = 300

const (
	convertedKindSpider = "spider"
	convertedKindRule   = "rule"
	convertedKindCMS    = "cms"
	convertedKindNative = "native"
)

type convertedSourceConfig struct {
	Kind        string            `json:"kind"`
	Name        string            `json:"name"`
	API         string            `json:"api,omitempty"`
	BaseURL     string            `json:"baseURL,omitempty"`
	Source      string            `json:"source,omitempty"`
	Ext         string            `json:"ext,omitempty"`
	StaticHosts []string          `json:"staticHosts"`
	Headers     map[string]string `json:"headers,omitempty"`
	Categories  []Category        `json:"categories,omitempty"`
	ConvertedFrom string          `json:"-"`
}

type convertedManifest struct {
	ID                string              `json:"id"`
	Name              string              `json:"name"`
	Version           string              `json:"version"`
	Description       string              `json:"description"`
	Runtime           string              `json:"runtime"`
	API               int                 `json:"api"`
	Adult             bool                `json:"adult"`
	Hosts             []string            `json:"hosts"`
	DynamicHosts      *ModuleDynamicHosts `json:"dynamicHosts,omitempty"`
	Capabilities      []string            `json:"capabilities"`
	AllowEmptyCatalog bool                `json:"allowEmptyCatalog"`
	ConvertedFrom     string              `json:"convertedFrom,omitempty"`
}

// convertedEntry 是一次转换里一个站点的结果，三选一：pkg 是已
// 生成的模块 zip；remote 是订阅里的 JS/PY 站点，需联网下载源
// 文件后再转换（prepareModule 负责下载，见 module_install.go）；
// skipped 是无法转换的原因说明，确认弹窗逐条展示，不再隐藏。
// entries 顺序与订阅 sites 顺序一致。
type convertedEntry struct {
	pkg     []byte
	remote  *remoteConvertedSite
	skipped string
}

// remoteConvertedSite 是订阅里待下载源文件的 JS/PY 站点。kind 为
// "js"/"py"；api 无扩展名无法预判时为 "auto"，下载后按内容识别。
// ext 是传给源 init/Spider.init 的参数（ext 文件本身被当作源文件
// 下载时 ext 为空）。
type remoteConvertedSite struct {
	name    string
	kind    string
	address string
	ext     string
	// searchable 是站点 searchable 字段：-1 未标注（按源本身判断），
	// 0 不可搜索，>=1 可搜索。
	searchable int
	// convertedFrom 标记导入来源（tvbox 配置站点为 "tvbox"），
	// 写进模块 manifest 供 Dart 侧 TVBOX 分类。
	convertedFrom string
}

// convertedLive 是 TVBox 配置 lives 里一条可导入的直播源（m3u/txt
// 播放列表地址），随 prepare 结果交给 Dart 侧走现有 iptv 导入
// （fetchLivePlaylist + LiveSourceStore）。ua/epg 是配置给的
// 请求 UA 与节目单地址（模板式 epg 由 Dart 侧忽略）。
type convertedLive struct {
	Name string `json:"name"`
	URL  string `json:"url"`
	EPG  string `json:"epg,omitempty"`
	UA   string `json:"ua,omitempty"`
}

// convertedWarehouse 是 TVBox 多仓配置（{"urls":[...]}）里的一条
// 配置地址，Dart 侧弹窗让用户选一条再导入，不静默全装。
type convertedWarehouse struct {
	Name string `json:"name"`
	URL  string `json:"url"`
}

// convertedConfigExtras 是 TVBox 配置里 sites 之外的部分：可导入
// 的 lives、多仓 urls，以及无法导入内容的逐项说明（proxy 直播、
// parses 解析接口等），确认弹窗逐条展示，不隐藏。配置被识别为
// TVBox（带 sites/lives/urls）时非空，即使三者皆空——prepareModule
// 据此在没有可装站源时仍返回确认信息而不是只抛一句错误。
type convertedConfigExtras struct {
	Lives      []convertedLive
	Warehouses []convertedWarehouse
	Skipped    []string
}

// convertSourcePackage 把非 zip 输入转换成单个模块 zip（多站点
// 订阅只取第一个，完整批量走 convertSourcePackages）。
func convertSourcePackage(raw []byte, origin string) ([]byte, error) {
	packages, err := convertSourcePackages(raw, origin)
	if err != nil {
		return nil, err
	}
	return packages[0], nil
}

// convertSourcePackages 把非 zip 输入转换成一个或多个模块 zip：
// MacCMS 订阅/配置数组/多行接口文本里的每个 CMS 站点各生成一个
// 模块，批量安装。origin 是本地文件路径或下载地址，仅用于名称
// 提取与裸 CMS 接口识别。订阅里的 JS/PY 站点需联网下载源文件，
// 本函数不下载（只返回已生成的包）；完整流程走
// convertSourcePackagesDetailed + prepareModule。
func convertSourcePackages(raw []byte, origin string) ([][]byte, error) {
	return convertSourcePackagesNamed(raw, origin, "")
}

// convertSourcePackagesNamed 同 convertSourcePackages，manualName
// 非空时作为手动添加源（CMS/JS/PY）的名称。
func convertSourcePackagesNamed(raw []byte, origin, manualName string) ([][]byte, error) {
	entries, extras, err := convertSourcePackagesDetailedFull(raw, origin, manualName)
	if err != nil {
		return nil, err
	}
	packages := [][]byte{}
	skipped := []string{}
	remote := 0
	for _, entry := range entries {
		switch {
		case entry.pkg != nil:
			packages = append(packages, entry.pkg)
		case entry.remote != nil:
			remote++
		case entry.skipped != "":
			skipped = append(skipped, entry.skipped)
		}
	}
	if len(packages) == 0 {
		if extras != nil && (len(extras.Lives) > 0 || len(extras.Warehouses) > 0) {
			return nil, errors.New("这是 TVBox 配置（含直播源或多仓地址），请通过模块导入安装")
		}
		if remote > 0 {
			return nil, fmt.Errorf("订阅里有 %d 个 JS/PY 站点，需联网下载源文件后转换，请通过模块导入安装", remote)
		}
		if len(skipped) > 0 {
			return nil, fmt.Errorf("没有可转换的站点：%s", strings.Join(skipped, "；"))
		}
		return nil, errors.New("没有可转换的站点")
	}
	return packages, nil
}

// convertSourcePackagesDetailed 同 convertSourcePackagesNamed，但
// 保留每个站点的完整结果（已生成包 / 待下载的 JS·PY 站点 /
// 无法转换的原因），供 prepareModule 下载 JS/PY 源文件并在确认
// 弹窗里逐条列出。
func convertSourcePackagesDetailed(raw []byte, origin, manualName string) ([]convertedEntry, error) {
	entries, _, err := convertSourcePackagesDetailedFull(raw, origin, manualName)
	return entries, err
}

// convertSourcePackagesDetailedFull 同 convertSourcePackagesDetailed，
// 另返回 TVBox 配置的 extras（lives/多仓/未导入说明），非 TVBox
// 输入为 nil。
func convertSourcePackagesDetailedFull(raw []byte, origin, manualName string) ([]convertedEntry, *convertedConfigExtras, error) {
	return convertSourcePackagesDetailedDepth(raw, origin, manualName, 0)
}

func convertSourcePackagesDetailedDepth(raw []byte, origin, manualName string, depth int) ([]convertedEntry, *convertedConfigExtras, error) {
	text := strings.TrimSpace(strings.TrimPrefix(string(raw), "\ufeff"))
	if text == "" {
		return nil, nil, errors.New("文件为空，无法转换安装")
	}
	if bytes.HasPrefix(raw, []byte("PK\x03\x04")) {
		return nil, nil, errors.New("安装包不是有效的 zip 文件")
	}
	// PY 源允许 GBK 等非 UTF-8 编码（detectPythonSource 保留
	// 原始字节交 Python 侧解码），UTF-8 校验只拦其余源类型。
	if isPythonSource(text, origin) {
		// 只有手动/订阅名覆盖源内名称；文件名仅作无源内名时的兜底，
		// 否则 myzys.py 这类 getName 有真名的源会被文件名盖掉，
		// 与插件版显示不一致。
		pyName := manualName
		if cleanSourceName(pyName) == "" {
			if extracted := pythonSourceName(raw, ""); extracted == "" || extracted == "本地 PY 源" {
				pyName = originFileName(origin)
			}
		}
		manifest, code, ok, err := convertPythonSourceNamedExt(raw, "", pyName)
		if err != nil {
			return nil, nil, err
		}
		if ok {
			pkg, err := zipModulePackage(manifest, code)
			if err != nil {
				return nil, nil, err
			}
			return []convertedEntry{{pkg: pkg}}, nil, nil
		}
		return nil, nil, errors.New("Python 源识别失败：未找到 class Spider")
	}
	if !utf8.Valid(raw) {
		return nil, nil, errors.New("源文件不是 UTF-8 编码，无法转换安装，请先转码为 UTF-8")
	}
	if strings.HasPrefix(text, "{") || strings.HasPrefix(text, "[") {
		if converted, extras, err := convertJSONSourceDetailed(text, origin, manualName); err == nil {
			return converted, extras, nil
		} else if !looksLikeJSSource(text) {
			return nil, nil, err
		}
	}
	if converted, err := convertBareCMSText(text); err == nil {
		if manualName != "" && len(converted) == 1 {
			if pkg, err := buildCMSModule(manualName, text, "手动添加的 CMS 源。", nil, nil); err == nil {
				return []convertedEntry{{pkg: pkg}}, nil, nil
			}
		}
		entries := make([]convertedEntry, len(converted))
		for index, pkg := range converted {
			entries[index] = convertedEntry{pkg: pkg}
		}
		return entries, nil, nil
	}
	if strings.HasPrefix(text, "<") {
		if isHTTPOrigin(origin) {
			pkg, err := buildCMSModule(manualName, origin, "由 CMS 接口地址转换安装。", nil, nil)
			if err != nil {
				return nil, nil, err
			}
			return []convertedEntry{{pkg: pkg}}, nil, nil
		}
		return nil, nil, errors.New("这是接口返回的 XML/HTML，不是源配置；请直接填 CMS 接口地址，或导入 .js 源 / CMS 配置 JSON")
	}
	if looksLikeJSSource(text) || looksLikeLXSource(text) || hasSourceExtension(origin, ".js") {
		pkg, err := convertJSSourceNamed(text, origin, manualName, "")
		if err != nil {
			return nil, nil, err
		}
		return []convertedEntry{{pkg: pkg}}, nil, nil
	}
	// TVBox 配置还有 base64 编码形态（整段配置编码成一行文本），
	// 解出 JSON 后按同一条链路处理，只解一层防嵌套套娃。
	if depth == 0 {
		if decoded, ok := decodeBase64Config(text); ok {
			return convertSourcePackagesDetailedDepth(decoded, origin, manualName, depth+1)
		}
	}
	return nil, nil, errors.New("无法识别的源格式：支持 .zip 模块包、JS 爬虫源（var spider）、DRpy 规则（var rule，js: 子集）、落雪音乐源（LX Music 自定义源 JS）、MacCMS 配置/接口、Python 源与 TVBox 配置 JSON")
}

func isHTTPOrigin(origin string) bool {
	parsed, err := url.Parse(strings.TrimSpace(origin))
	return err == nil && (parsed.Scheme == "http" || parsed.Scheme == "https") && parsed.Host != ""
}

func hasSourceExtension(origin, extension string) bool {
	name := origin
	if parsed, err := url.Parse(origin); err == nil && parsed.Path != "" {
		name = parsed.Path
	}
	return strings.HasSuffix(strings.ToLower(name), extension)
}

var pythonSourcePattern = regexp.MustCompile(`(?m)^\s*(from\s+base\.spider\s+import|class\s+Spider\b|def\s+(homeContent|categoryContent|detailContent|playerContent|searchContent)\s*\()`)

func isPythonSource(text, origin string) bool {
	return hasSourceExtension(origin, ".py") || pythonSourcePattern.MatchString(text)
}

var jsSourcePattern = regexp.MustCompile(`(?m)(var\s+spider\s*=|var\s+rule\s*=|module\.exports\s*=|exports\.(home|category|detail|search|play)\s*=|function\s+(homeContent|categoryContent)\s*\()`)

func looksLikeJSSource(text string) bool {
	return jsSourcePattern.MatchString(text)
}

// ---- 模块包生成 ----

func buildConvertedModule(kind, name, description, seed string, search bool, config convertedSourceConfig) ([]byte, error) {
	name = cleanSourceName(name)
	if name == "" {
		name = "转换源"
	}
	config.Name = name
	if config.StaticHosts == nil {
		config.StaticHosts = []string{}
	}
	configJSON, err := json.Marshal(config)
	if err != nil {
		return nil, err
	}
	code := strings.Replace(convertedSourceWrapper, "__CONFIG_JSON__", string(configJSON), 1)
	if len(code) > moduleEntryBytes {
		return nil, fmt.Errorf("转换后的 %s 超过 %d MB，源文件过大", moduleEntry, moduleEntryBytes>>20)
	}
	httpsOnly := false
	capabilities := []string{}
	if search {
		capabilities = append(capabilities, "search")
	}
	manifest := convertedManifest{
		ID:                convertedModuleID(kind, name, seed),
		Name:              name,
		Version:           "1.0.0",
		Description:       description,
		Runtime:           moduleRuntimeJS,
		API:               2,
		Adult:             looksAdultName(name),
		Hosts:             config.StaticHosts,
		DynamicHosts:      &ModuleDynamicHosts{Mode: dynamicHostModeScript, Max: dynamicHostsMaxLimit, HTTPSOnly: &httpsOnly, IncludeSubdomains: true},
		Capabilities:      capabilities,
		AllowEmptyCatalog: true,
		ConvertedFrom:     config.ConvertedFrom,
	}
	manifestJSON, err := json.MarshalIndent(manifest, "", "  ")
	if err != nil {
		return nil, err
	}
	if _, err := parseModule(manifestJSON, []byte(code)); err != nil {
		return nil, fmt.Errorf("转换生成的模块无效：%w", err)
	}
	var buffer bytes.Buffer
	archive := zip.NewWriter(&buffer)
	for _, file := range []struct {
		name string
		data []byte
	}{
		{moduleManifest, manifestJSON},
		{moduleEntry, []byte(code)},
	} {
		writer, err := archive.Create(file.name)
		if err != nil {
			return nil, err
		}
		if _, err := writer.Write(file.data); err != nil {
			return nil, err
		}
	}
	if err := archive.Close(); err != nil {
		return nil, err
	}
	return buffer.Bytes(), nil
}

func zipModulePackage(manifest, code []byte) ([]byte, error) {
	if _, err := parseModule(manifest, code); err != nil {
		return nil, fmt.Errorf("转换生成的模块无效：%w", err)
	}
	var buffer bytes.Buffer
	archive := zip.NewWriter(&buffer)
	for _, file := range []struct {
		name string
		data []byte
	}{{moduleManifest, manifest}, {moduleEntry, code}} {
		writer, err := archive.Create(file.name)
		if err != nil {
			return nil, err
		}
		if _, err := writer.Write(file.data); err != nil {
			return nil, err
		}
	}
	if err := archive.Close(); err != nil {
		return nil, err
	}
	return buffer.Bytes(), nil
}

func convertedModuleID(kind, name, seed string) string {
	prefix := "js-"
	switch kind {
	case convertedKindRule:
		prefix = "rule-"
	case convertedKindCMS:
		prefix = "cms-"
	case convertedKindLX:
		prefix = "lx-"
	}
	sum := sha256.Sum256([]byte(kind + "\n" + name + "\n" + seed))
	hash := hex.EncodeToString(sum[:])[:10]
	slug := asciiSlug(name)
	if slug != "" {
		return prefix + slug + "-" + hash
	}
	return prefix + hash
}

func asciiSlug(name string) string {
	var builder strings.Builder
	lastDash := true
	for _, char := range strings.ToLower(name) {
		if (char >= 'a' && char <= 'z') || (char >= '0' && char <= '9') {
			builder.WriteRune(char)
			lastDash = false
		} else if !lastDash {
			builder.WriteByte('-')
			lastDash = true
		}
		if builder.Len() >= 12 {
			break
		}
	}
	return strings.Trim(builder.String(), "-")
}

func looksAdultName(name string) bool {
	lower := strings.ToLower(name)
	for _, keyword := range []string{"成人", "福利", "伦理", "情色", "18禁", "adult", "porn"} {
		if strings.Contains(lower, keyword) {
			return true
		}
	}
	return false
}

func cleanSourceName(name string) string {
	name = strings.TrimSpace(name)
	name = strings.TrimLeftFunc(name, func(char rune) bool {
		return !unicode.IsLetter(char) && !unicode.IsDigit(char)
	})
	name = strings.Join(strings.Fields(name), " ")
	runes := []rune(name)
	if len(runes) > 40 {
		name = strings.TrimSpace(string(runes[:40]))
	}
	return name
}

// ---- JS 爬虫 / DRpy 规则转换 ----

var (
	ruleVarPattern     = regexp.MustCompile(`(?m)(var|let|const)\s+rule\s*=`)
	spiderVarPattern   = regexp.MustCompile(`(?m)(var|let|const)?\s*spider\s*=\s*\{`)
	exportsFuncPattern = regexp.MustCompile(`(?m)((home|category|detail)\s*[:=]\s*(function|\()|^\s*(async\s+)?(home|category|detail)\s*\([^)]*\)\s*\{)`)
	nativeFuncPattern  = regexp.MustCompile(`(?m)((categories|catalogPage)\s*[:=]\s*(function|\()|^\s*(categories|catalogPage)\s*\([^)]*\)\s*\{)`)
	ruleFieldPattern   = regexp.MustCompile(`(?m)(host|searchUrl|一级|二级)\s*:`)
	searchFuncPattern  = regexp.MustCompile(`(?m)(search\s*[:=]\s*(function|\()|^\s*(async\s+)?search\s*\([^)]*\)\s*\{|searchable\s*:\s*[12])`)
	esModulePattern    = regexp.MustCompile(`(?m)^\s*(import\s+[\w{'"]|export\s+(default|const|let|var|function|class|\{))`)
	baseURLPattern     = regexp.MustCompile(`(?i)(?:HOST|host|baseUrl|baseURL|apiUrl|API)\s*[:=]\s*['"](https?://[^'"]+)['"]`)
)

func convertJSSource(source, origin string) ([]byte, error) {
	return convertJSSourceNamed(source, origin, "", "")
}

// convertJSSourceNamed 同 convertJSSource，name 非空时覆盖从源码
// 提取的名称（订阅站点名/手动添加名优先），ext 是 TVBox 订阅给
// 源的初始化参数，运行时传给 spider.init(ext)。
func convertJSSourceNamed(source, origin, name, ext string) ([]byte, error) {
	return convertJSSourceNamedSearch(source, origin, name, ext, -1)
}

// convertJSSourceNamedSearch 同 convertJSSourceNamed，searchable 是
// TVBox 站点的 searchable 字段（-1 未标注按源码判断，0 强制不可
// 搜索，>=1 强制可搜索——spider 的 searchContent 未必能被正则
// 识别，配置标注优先）。
func convertJSSourceNamedSearch(source, origin, name, ext string, searchable int) ([]byte, error) {
	return convertJSSourceNamedSearchFrom(source, origin, name, ext, searchable, "")
}

func convertJSSourceNamedSearchFrom(source, origin, name, ext string, searchable int, convertedFrom string) ([]byte, error) {
	// 落雪音乐源先识别：它也是 .js，但结构与爬虫源完全不同
	// （globalThis.lx 事件取链），走专用转换（source_lx.go）。
	if looksLikeLXSource(source) {
		return convertLXSourceNamed(source, origin, name)
	}
	if esModulePattern.MatchString(source) {
		return nil, errors.New("ES module 语法的 JS 源暂不支持转换安装，请改用 var spider / var rule / module.exports 形态")
	}
	if _, err := goja.Compile("converted-source", "(function(module, exports) {\n"+source+"\n})", true); err != nil {
		return nil, fmt.Errorf("JS 源语法无法解析：%w", err)
	}
	hasRuleVar := ruleVarPattern.MatchString(source)
	hasSpiderVar := spiderVarPattern.MatchString(source)
	hasRuleFields := ruleFieldPattern.MatchString(source)
	hasExportsFuncs := exportsFuncPattern.MatchString(source)
	kind := convertedKindSpider
	description := "由 JS 爬虫源转换安装（原源码内嵌，request/pdfa/CryptoJS 子集桥接）；运行时可通过动态域名访问发现的公网域名。"
	switch {
	case nativeFuncPattern.MatchString(source) && !hasSpiderVar && !hasRuleVar:
		kind = convertedKindNative
		description = "由 guo 模块 main.js 转换安装（原源码内嵌）；运行时可通过动态域名访问发现的公网域名。"
	case hasRuleVar && hasRuleFields && !hasSpiderVar:
		kind = convertedKindRule
	case !hasSpiderVar && !hasExportsFuncs && hasRuleFields:
		kind = convertedKindRule
	case !hasSpiderVar && !hasExportsFuncs && !hasRuleFields:
		return nil, errors.New("未识别到 spider / rule / module.exports 源结构，无法转换")
	}
	if kind == convertedKindRule {
		description = "由 DRpy 规则转换安装（支持 js: 代码与函数式子集，经典选择器规则不支持）；运行时可通过动态域名访问发现的公网域名。"
		if err := validateRuleStages(source); err != nil {
			return nil, err
		}
	}
	if cleanSourceName(name) == "" {
		name = extractJSName(source, origin, kind)
	}
	baseURL := extractBaseURL(source)
	seed := baseURL
	if seed == "" {
		seed = firstExtractedHost(source)
	}
	if ext != "" {
		// 同一 JS 文件配不同 ext 是不同站点，模块 ID 须区分。
		seed += "\x00ext\x00" + ext
	}
	search := searchFuncPattern.MatchString(source)
	if kind == convertedKindRule && regexp.MustCompile(`searchable\s*:\s*0`).MatchString(source) {
		search = false
	}
	// 函数式 rule（search 为函数/js: 字段）没有 searchUrl 也能搜；
	// 只有阶段式规则才靠 searchUrl+搜索。
	if kind == convertedKindRule && !strings.Contains(source, "searchUrl") &&
		!ruleFunctionFields(source)["search"] {
		search = false
	}
	if searchable == 0 {
		search = false
	} else if searchable >= 1 {
		search = true
	}
	config := convertedSourceConfig{
		Kind:          kind,
		BaseURL:       baseURL,
		Source:        source,
		Ext:           ext,
		StaticHosts:   extractSourceHosts(source),
		ConvertedFrom: convertedFrom,
	}
	return buildConvertedModule(kind, name, description, seed, search, config)
}

// ruleFunctionFields 识别 rule 对象里的 TVBox 函数式字段
// （home/category/detail/search/play 为函数、箭头函数、方法简写
// 或 js: 字符串）。黄果短剧这类源就是 var rule + title/host/url/
// class_name/class_url + home/category/detail/play/search 函数，
// 没有一级/二级，运行时按 spider 适配（分类取 class_name/class_url
// 或 home().class，列表/详情/播放/搜索直接调函数）。
var (
	ruleFuncFieldPattern = regexp.MustCompile("(?m)(?:^|[,{\\n])\\s*['\"]?(home|category|detail|search|play)['\"]?\\s*:\\s*(?:async\\s+)?(?:function|\\(|['\"`]js:)")
	ruleFuncShortPattern = regexp.MustCompile(`(?m)^\s*(?:async\s+)?(home|category|detail|search|play)\s*\([^)]*\)\s*\{`)
)

func ruleFunctionFields(source string) map[string]bool {
	fields := map[string]bool{}
	for _, pattern := range []*regexp.Regexp{ruleFuncFieldPattern, ruleFuncShortPattern} {
		for _, match := range pattern.FindAllStringSubmatch(source, -1) {
			fields[match[1]] = true
		}
	}
	return fields
}

// validateRuleStages 在转换时拒绝纯经典选择器规则；混合规则（部分 js:、
// 部分选择器）放行，运行时在对应阶段给出明确报错。函数式 rule
// （home/category/detail 等函数字段、无一级/二级）同样放行。
func validateRuleStages(source string) error {
	stages := []string{"一级", "二级", "搜索", "推荐", "lazy"}
	present := 0
	supported := 0
	for _, stage := range stages {
		switch ruleStageKind(source, stage) {
		case "missing":
		case "js", "function", "star":
			present++
			supported++
		default:
			present++
		}
	}
	functions := ruleFunctionFields(source)
	if functions["home"] || functions["category"] || functions["detail"] {
		present++
		supported++
	}
	if present == 0 {
		return errors.New("DRpy 规则缺少一级/二级等字段，无法转换")
	}
	if supported == 0 {
		return errors.New("经典 DRpy 选择器规则暂不支持：只支持一级/二级/搜索/lazy 为 js: 代码或函数的规则")
	}
	return nil
}

func ruleStageKind(source, stage string) string {
	pattern := regexp.MustCompile(`(?m)(?:^|[,{\n])\s*['"]?` + regexp.QuoteMeta(stage) + `['"]?\s*:\s*`)
	location := pattern.FindStringIndex(source)
	if location == nil {
		return "missing"
	}
	rest := strings.TrimSpace(source[location[1]:])
	switch {
	case strings.HasPrefix(rest, "function"), strings.HasPrefix(rest, "("):
		return "function"
	case strings.HasPrefix(rest, "{"):
		return "object"
	case strings.HasPrefix(rest, "'"), strings.HasPrefix(rest, `"`), strings.HasPrefix(rest, "`"):
		value := strings.TrimSpace(rest[1:])
		if strings.HasPrefix(value, "js:") {
			return "js"
		}
		if strings.HasPrefix(value, "*") {
			return "star"
		}
		if value == "" || strings.HasPrefix(value, "'") || strings.HasPrefix(value, `"`) {
			return "missing"
		}
		return "classic"
	default:
		return "classic"
	}
}

func extractBaseURL(source string) string {
	match := baseURLPattern.FindStringSubmatch(source)
	if match == nil {
		return ""
	}
	parsed, err := url.Parse(match[1])
	if err != nil || parsed.Host == "" {
		return ""
	}
	return parsed.Scheme + "://" + parsed.Host
}

func firstExtractedHost(source string) string {
	hosts := extractSourceHosts(source)
	if len(hosts) == 0 {
		return ""
	}
	return hosts[0]
}

var (
	sourceURLPattern  = regexp.MustCompile(`(?i)https?://([a-z0-9](?:[a-z0-9.-]*[a-z0-9])?)(?::\d{1,5})?(?:[/?#"'\\\s<>]|$)`)
	protocolRelative  = regexp.MustCompile(`["']//([a-z0-9](?:[a-z0-9.-]*[a-z0-9])?)(?:[/?#"'\\]|$)`)
	reservedHostTLDs  = map[string]bool{"localhost": true, "local": true, "internal": true, "intranet": true, "corp": true, "home": true, "lan": true, "arpa": true, "invalid": true, "test": true, "example": true}
	filteredHostNames = map[string]bool{"example.com": true, "example.net": true, "example.org": true, "www.w3.org": true, "w3.org": true}
)

func extractSourceHosts(source string) []string {
	normalized := strings.ReplaceAll(source, `\/`, "/")
	counts := map[string]int{}
	for _, pattern := range []*regexp.Regexp{sourceURLPattern, protocolRelative} {
		for _, match := range pattern.FindAllStringSubmatch(normalized, -1) {
			host := strings.ToLower(strings.TrimSuffix(match[1], "."))
			if validStaticHost(host) {
				counts[host]++
			}
		}
	}
	hosts := make([]string, 0, len(counts))
	for host := range counts {
		hosts = append(hosts, host)
	}
	sort.Slice(hosts, func(i, j int) bool {
		if counts[hosts[i]] != counts[hosts[j]] {
			return counts[hosts[i]] > counts[hosts[j]]
		}
		return hosts[i] < hosts[j]
	})
	if len(hosts) > 24 {
		hosts = hosts[:24]
	}
	// 同一注册域名下出现多个子域名时补 *.域名，覆盖线路轮换；精确域名保留。
	subdomains := map[string]map[string]bool{}
	for _, host := range hosts {
		if _, err := netip.ParseAddr(host); err == nil {
			continue
		}
		etld1, err := publicsuffix.EffectiveTLDPlusOne(host)
		if err != nil || etld1 == host {
			continue
		}
		if subdomains[etld1] == nil {
			subdomains[etld1] = map[string]bool{}
		}
		subdomains[etld1][host] = true
	}
	result := append([]string{}, hosts...)
	for etld1, set := range subdomains {
		if len(set) >= 2 && len(result) < 32 {
			result = append(result, "*."+etld1)
		}
	}
	sort.Strings(result)
	return result
}

func validStaticHost(host string) bool {
	if host == "" || len(host) > 253 || filteredHostNames[host] {
		return false
	}
	if address, err := netip.ParseAddr(host); err == nil {
		return !address.IsPrivate() && !address.IsLoopback() && !address.IsLinkLocalUnicast() &&
			!address.IsLinkLocalMulticast() && !address.IsUnspecified() && !address.IsMulticast()
	}
	labels := strings.Split(host, ".")
	if len(labels) < 2 {
		return false
	}
	tld := labels[len(labels)-1]
	if len(tld) < 2 || reservedHostTLDs[tld] {
		return false
	}
	for _, char := range tld {
		if char < 'a' || char > 'z' {
			return false
		}
	}
	for _, label := range labels {
		if label == "" || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' {
			return false
		}
		for _, char := range label {
			if !(char >= 'a' && char <= 'z' || char >= '0' && char <= '9' || char == '-') {
				return false
			}
		}
	}
	return true
}

// ---- JS 源名称提取 ----

var (
	ruleTitlePattern = regexp.MustCompile(`(?m)(?:^|[,{\n])\s*['"]?title['"]?\s*:\s*['"]([^'"]{1,40})['"]`)
	atNamePattern    = regexp.MustCompile(`(?m)@name\s+([^\n*]{1,40})`)
	lanUploadPrefixPattern = regexp.MustCompile(`^lan-[0-9a-f]{24}-`)
)

var jsNameFieldPattern = regexp.MustCompile(`(?m)(?:^|[,{\n])\s*['"]?(?:title|name)['"]?\s*:\s*['"]([^'"]{1,40})['"]`)

// jsNameHead 只取第一个函数定义之前的源码头：rule/spider 对象的
// title/name 字段都在这里，函数体里的 name: "正片" 是剧集/线路名，
// 全文正则会误抓成源名（myzys.js 即如此，插件版显示文件名）。
func jsNameHead(source string) string {
	head := source
	if index := strings.Index(head, "function"); index >= 0 {
		head = head[:index]
	}
	if len(head) > 8192 {
		head = head[:8192]
	}
	return head
}

func extractJSName(source, origin, kind string) string {
	head := jsNameHead(source)
	if match := ruleTitlePattern.FindStringSubmatch(head); match != nil {
		if name := cleanSourceName(match[1]); name != "" && !isGenericSourceName(name) {
			return name
		}
	}
	if match := atNamePattern.FindStringSubmatch(source); match != nil {
		if name := cleanSourceName(match[1]); name != "" && !isGenericSourceName(name) {
			return name
		}
	}
	if name := extractCommentName(source); name != "" {
		return name
	}
	if match := jsNameFieldPattern.FindStringSubmatch(head); match != nil {
		if name := cleanSourceName(match[1]); name != "" && !isGenericSourceName(name) {
			return name
		}
	}
	if name := originFileName(origin); name != "" {
		return name
	}
	return "本地 JS 源"
}

func extractCommentName(source string) string {
	lines := strings.Split(source, "\n")
	if len(lines) > 40 {
		lines = lines[:40]
	}
	skipWords := []string{"copyright", "license", "http://", "https://", "版本", "站点", "作者", "导入", "说明", "实测", "注意", "依据", "工作原理", "更新", "官网", "备用"}
	for _, line := range lines {
		text := strings.TrimSpace(line)
		if !strings.HasPrefix(text, "//") && !strings.HasPrefix(text, "/*") && !strings.HasPrefix(text, "*") {
			continue
		}
		text = strings.TrimPrefix(text, "//")
		text = strings.TrimPrefix(text, "/*")
		text = strings.TrimPrefix(text, "/*!")
		text = strings.TrimSpace(strings.TrimPrefix(text, "*"))
		if text == "" || strings.HasPrefix(text, "=") || strings.HasPrefix(text, "-") {
			continue
		}
		lower := strings.ToLower(text)
		skipped := false
		for _, word := range skipWords {
			if strings.Contains(lower, word) {
				skipped = true
				break
			}
		}
		if skipped {
			continue
		}
		for _, separator := range []string{"——", "—", " - ", "：", ":", "【", "|"} {
			if index := strings.Index(text, separator); index > 0 {
				text = text[:index]
				break
			}
		}
		text = strings.TrimSpace(text)
		for _, suffix := range []string{"视频源", "爬虫源", "影视源", "JS源", "js源"} {
			text = strings.TrimSuffix(text, suffix)
		}
		if index := strings.IndexAny(text, "（("); index > 0 {
			text = text[:index]
		}
		name := cleanSourceName(text)
		runes := []rune(name)
		if len(runes) >= 2 && len(runes) <= 24 && !isGenericSourceName(name) && containsLetter(name) {
			return name
		}
		// 只认第一行有效注释：首行是泛称/说明时不再往下 scavenging
		// 描述行（myzys.js 会误取「播放直连」），回落文件名与插件版一致。
		return ""
	}
	return ""
}

func containsLetter(text string) bool {
	for _, char := range text {
		if unicode.IsLetter(char) {
			return true
		}
	}
	return false
}

func isGenericSourceName(name string) bool {
	switch strings.ToLower(strings.TrimSpace(name)) {
	case "", "源", "视频源", "爬虫源", "影视", "视频", "main", "index", "source", "spider", "rule", "module", "converted", "module-picked", "js", "cms", "gnoix js", "gnoix", "本地 js 源", "本地 py 源", "python 源", "转换源", "正片", "全集", "播放", "默认", "默认线路", "线路一", "线路二", "线路三", "第1集", "第一集":
		return true
	}
	return false
}

func originFileName(origin string) string {
	name := strings.TrimSpace(origin)
	if parsed, err := url.Parse(name); err == nil && parsed.Path != "" {
		name = parsed.Path
	}
	name = path.Base(strings.ReplaceAll(name, `\`, "/"))
	if unescaped, err := url.PathUnescape(name); err == nil {
		name = unescaped
	}
	// 局域网上传落盘名带 lan-<24位hex>- 前缀（防并发覆盖），
	// 命名回落到文件名时剥掉，别把 token 带进源名。
	name = lanUploadPrefixPattern.ReplaceAllString(name, "")
	name = strings.TrimSuffix(name, path.Ext(name))
	name = cleanSourceName(name)
	if isGenericSourceName(name) || len([]rune(name)) < 2 {
		return ""
	}
	return name
}

// ---- MacCMS / TVBox 订阅转换 ----

func buildCMSModule(name, api, note string, headers map[string]string, categories []Category) ([]byte, error) {
	return buildCMSModuleSearch(name, api, note, headers, categories, true)
}

// buildCMSModuleSearch 同 buildCMSModule，search=false 时不声明
// 搜索能力（TVBox 站点 searchable=0）。
func buildCMSModuleSearch(name, api, note string, headers map[string]string, categories []Category, search bool) ([]byte, error) {
	return buildCMSModuleSearchFrom(name, api, note, headers, categories, search, "")
}

func buildCMSModuleSearchFrom(name, api, note string, headers map[string]string, categories []Category, search bool, convertedFrom string) ([]byte, error) {
	normalizedAPI, baseURL, host, err := normalizeCMSAPI(api)
	if err != nil {
		return nil, err
	}
	if cleanSourceName(name) == "" {
		name = host
	}
	description := "由 MacCMS 采集接口转换安装（ac=list/videolist/detail 标准接口）；播放与封面域名运行时通过动态域名访问。"
	if note != "" {
		description = note + description
	}
	config := convertedSourceConfig{
		Kind:          convertedKindCMS,
		API:           normalizedAPI,
		BaseURL:       baseURL,
		StaticHosts:   []string{host},
		Headers:       headers,
		Categories:    categories,
		ConvertedFrom: convertedFrom,
	}
	return buildConvertedModule(convertedKindCMS, name, description, normalizedAPI, search, config)
}

func normalizeCMSAPI(api string) (normalized, baseURL, host string, err error) {
	api = strings.TrimSpace(api)
	if api == "" {
		return "", "", "", errors.New("CMS 配置缺少 api 接口地址")
	}
	if strings.HasSuffix(strings.ToLower(api), ".js") || strings.HasSuffix(strings.ToLower(api), ".py") {
		return "", "", "", errors.New("这是 JS/PY 站点地址，不是 CMS 接口；请单独导入该 .js 文件")
	}
	if !strings.Contains(api, "://") {
		api = "https://" + api
	}
	parsed, parseErr := url.Parse(api)
	if parseErr != nil || parsed.Host == "" || (parsed.Scheme != "http" && parsed.Scheme != "https") {
		return "", "", "", fmt.Errorf("CMS 接口地址无效：%s", api)
	}
	if parsed.Path == "" || parsed.Path == "/" {
		parsed.Path = "/api.php/provide/vod/"
	}
	// 去掉 ac 等一次性查询参数，保留接口自身的固定参数。
	query := parsed.Query()
	for _, key := range []string{"ac", "t", "pg", "wd", "ids"} {
		query.Del(key)
	}
	parsed.RawQuery = query.Encode()
	parsed.Fragment = ""
	// 中文域名（IDN）转 punycode 再存，运行时请求与域名白名单
	// 都按 ASCII 域名走。
	if ascii := punycodeHost(parsed.Hostname()); ascii != "" {
		if port := parsed.Port(); port != "" {
			parsed.Host = net.JoinHostPort(ascii, port)
		} else {
			parsed.Host = ascii
		}
	}
	return parsed.String(), parsed.Scheme + "://" + parsed.Host, strings.ToLower(parsed.Hostname()), nil
}

func convertBareCMSText(text string) ([][]byte, error) {
	lines := []string{}
	for _, line := range strings.Split(text, "\n") {
		if line = strings.TrimSpace(line); line != "" && !strings.HasPrefix(line, "#") {
			lines = append(lines, line)
		}
	}
	if len(lines) == 0 || len(lines) > 200 {
		return nil, errors.New("not bare cms text")
	}
	type entry struct{ name, api string }
	entries := []entry{}
	for _, line := range lines {
		name, api := "", line
		for _, separator := range []string{",", "，", "$", "|", "\t"} {
			if index := strings.Index(line, separator); index > 0 {
				candidate := strings.TrimSpace(line[index+len(separator):])
				if strings.Contains(candidate, "://") || strings.Contains(candidate, "/api") {
					name = strings.TrimSpace(line[:index])
					api = candidate
				}
				break
			}
		}
		if !strings.Contains(api, "://") && !strings.Contains(api, "/api.php") {
			return nil, errors.New("not bare cms text")
		}
		if strings.ContainsAny(api, " \t") {
			return nil, errors.New("not bare cms text")
		}
		entries = append(entries, entry{name: name, api: api})
	}
	note := ""
	if len(entries) > 1 {
		note = fmt.Sprintf("多接口文本共 %d 个 CMS 接口，本次全部安装；", len(entries))
	}
	packages := [][]byte{}
	seen := map[string]bool{}
	for _, entry := range entries {
		normalized, _, _, err := normalizeCMSAPI(entry.api)
		if err != nil {
			return nil, err
		}
		if seen[normalized] {
			continue
		}
		seen[normalized] = true
		pkg, err := buildCMSModule(entry.name, entry.api, note, nil, nil)
		if err != nil {
			return nil, err
		}
		packages = append(packages, pkg)
	}
	return packages, nil
}

// convertJSONSourceDetailed 解析 JSON 形态输入：TVBox 配置
// （sites/lives/urls/parses）、单个 TVBox 站点、裸 CMS 配置、
// CMS 配置数组。TVBox 配置的 sites 走站点转换，lives/多仓/
// 未导入说明进 extras 交 prepareModule/Dart 处理。
func convertJSONSourceDetailed(text, origin, manualName string) ([]convertedEntry, *convertedConfigExtras, error) {
	var decoded any
	if err := json.Unmarshal([]byte(cleanTolerantJSON(text)), &decoded); err != nil {
		// 配置前后带杂质（说明文字等）时截取首尾大括号再试一次。
		trimmed := extractJSONObjectText(text)
		if trimmed == "" || json.Unmarshal([]byte(cleanTolerantJSON(trimmed)), &decoded) != nil {
			return nil, nil, fmt.Errorf("JSON 配置无法解析：%w", err)
		}
	}
	switch value := decoded.(type) {
	case map[string]any:
		if isTVBoxConfig(value) {
			return convertTVBoxConfig(value, origin)
		}
		if isTVBoxSiteLike(value) {
			// 单个 TVBox 站点对象（手动添加粘贴的 type 3 等）。
			entries, err := convertTVBoxSitesDetailed([]any{value}, origin, "")
			return entries, nil, err
		}
		if api := firstStringField(value, "api", "apiUrl", "api_url", "url", "baseUrl", "base_url", "address"); api != "" {
			name := firstStringField(value, "name", "title", "key")
			if manualName != "" {
				name = manualName
			}
			pkg, err := buildCMSModule(name, api, "", headerMapField(value), categoriesField(value))
			if err != nil {
				return nil, nil, err
			}
			return []convertedEntry{{pkg: pkg}}, nil, nil
		}
		if _, hasList := value["list"]; hasList && isHTTPOrigin(origin) {
			pkg, err := buildCMSModule(manualName, origin, "由 CMS 接口地址转换安装。", nil, nil)
			if err != nil {
				return nil, nil, err
			}
			return []convertedEntry{{pkg: pkg}}, nil, nil
		}
		if _, hasClass := value["class"]; hasClass && isHTTPOrigin(origin) {
			pkg, err := buildCMSModule(manualName, origin, "由 CMS 接口地址转换安装。", nil, nil)
			if err != nil {
				return nil, nil, err
			}
			return []convertedEntry{{pkg: pkg}}, nil, nil
		}
		return nil, nil, errors.New("JSON 里没有 CMS 接口（api）或 TVBox sites，无法转换")
	case []any:
		entries := []convertedEntry{}
		var extras *convertedConfigExtras
		seen := map[string]bool{}
		for _, item := range value {
			entry, ok := item.(map[string]any)
			if !ok {
				continue
			}
			if isTVBoxConfig(entry) {
				converted, configExtras, err := convertTVBoxConfig(entry, origin)
				if err != nil {
					return nil, nil, err
				}
				entries = append(entries, converted...)
				extras = mergeConfigExtras(extras, configExtras)
				continue
			}
			if isTVBoxSiteLike(entry) {
				converted, err := convertTVBoxSitesDetailed([]any{entry}, origin, "")
				if err != nil {
					return nil, nil, err
				}
				entries = append(entries, converted...)
				continue
			}
			api := firstStringField(entry, "api", "apiUrl", "url", "baseUrl")
			if api == "" {
				continue
			}
			normalized, _, _, err := normalizeCMSAPI(api)
			if err != nil {
				continue
			}
			if seen[normalized] {
				continue
			}
			seen[normalized] = true
			if len(entries) >= cmsBatchMaxSites {
				// 先查上限再建包：buildCMSModule 要拼 71KB wrapper
				// 并 goja.Compile，几万条目全建完才报错会被导入放大。
				return nil, nil, fmt.Errorf("站点过多（超过 %d 个），请拆分订阅后导入", cmsBatchMaxSites)
			}
			note := ""
			if len(value) > 1 {
				note = "CMS 配置数组，本次全部安装；"
			}
			pkg, err := buildCMSModule(firstStringField(entry, "name", "title", "key"), api, note, headerMapField(entry), categoriesField(entry))
			if err != nil {
				return nil, nil, err
			}
			entries = append(entries, convertedEntry{pkg: pkg})
		}
		if len(entries) == 0 && extras == nil {
			return nil, nil, errors.New("JSON 数组里没有 CMS 配置，无法转换")
		}
		if count := countConvertible(entries); count > cmsBatchMaxSites {
			return nil, nil, fmt.Errorf("站点过多（%d 个，上限 %d），请拆分订阅后导入", count, cmsBatchMaxSites)
		}
		return entries, extras, nil
	default:
		return nil, nil, errors.New("无法识别的 JSON 源配置")
	}
}

// isTVBoxConfig 判断对象是否为 TVBox 配置（带 sites/lives/urls
// 数组任一），区别于单个站点与裸 CMS 配置。
func isTVBoxConfig(value map[string]any) bool {
	for _, key := range []string{"sites", "lives", "urls"} {
		if _, ok := value[key].([]any); ok {
			return true
		}
	}
	return false
}

// convertTVBoxConfig 转换一份 TVBox 配置：sites 逐个分类转换，
// lives 解析成可导入直播源（不支持的逐项说明），urls 多仓
// 交 Dart 弹窗选择（与 sites 并存时只说明不展开，避免一次
// 导入把多个仓库全装上），parses 解析接口不导入并说明。
// spider 是 JAR 爬虫的 jar 地址（安卓 DexClassLoader 加载，
// 非安卓站点逐项标注跳过）；wallpaper 忽略。
func convertTVBoxConfig(config map[string]any, origin string) ([]convertedEntry, *convertedConfigExtras, error) {
	extras := &convertedConfigExtras{}
	var entries []convertedEntry
	if sites, ok := config["sites"].([]any); ok && len(sites) > 0 {
		converted, err := convertTVBoxSitesDetailed(sites, origin, firstStringField(config, "spider"))
		if err != nil {
			return nil, nil, err
		}
		entries = converted
	}
	if lives, ok := config["lives"].([]any); ok {
		extras.Lives, extras.Skipped = parseTVBoxLives(lives, origin)
	}
	if urls, ok := config["urls"].([]any); ok && len(urls) > 0 {
		warehouses := parseTVBoxWarehouses(urls, origin)
		if len(entries) > 0 || len(extras.Lives) > 0 {
			if len(warehouses) > 0 {
				extras.Skipped = append(extras.Skipped,
					fmt.Sprintf("配置还含 %d 个多仓地址，本次未展开；需要时单独导入多仓地址再选择", len(warehouses)))
			}
		} else {
			extras.Warehouses = warehouses
		}
	}
	if parses, ok := config["parses"].([]any); ok && len(parses) > 0 {
		extras.Skipped = append(extras.Skipped,
			fmt.Sprintf("解析接口（parses）%d 个未导入：本应用不使用 TVBox 解析接口，播放走站源自身线路", len(parses)))
	}
	return entries, extras, nil
}

func mergeConfigExtras(base, next *convertedConfigExtras) *convertedConfigExtras {
	if next == nil {
		return base
	}
	if base == nil {
		return next
	}
	base.Lives = append(base.Lives, next.Lives...)
	base.Warehouses = append(base.Warehouses, next.Warehouses...)
	base.Skipped = append(base.Skipped, next.Skipped...)
	return base
}

// tvBoxMaxLives 是一次导入最多带入的直播源数，防超大配置刷爆
// iptv 列表；正常配置远低于此。
const tvBoxMaxLives = 50

// parseTVBoxLives 解析 lives 数组：url 为 http(s) m3u/txt 播放
// 列表的收为可导入直播源（相对地址按配置地址补全，中文域名
// 转 punycode）；proxy://（需 spider jar/本地代理）、本地文件、
// 内网地址、hide 标记的逐项给出未导入原因，不隐藏。epg/logo
// 模板（{name}/{date} 占位）原样透传 epg，Dart 侧只用普通
// XMLTV 地址，logo 不导入。
func parseTVBoxLives(lives []any, origin string) ([]convertedLive, []string) {
	importable := []convertedLive{}
	skipped := []string{}
	seen := map[string]bool{}
	for _, item := range lives {
		live, ok := item.(map[string]any)
		if !ok {
			continue
		}
		name := cleanSourceName(firstStringField(live, "name", "key"))
		if name == "" {
			name = "直播源"
		}
		skip := func(reason string) {
			skipped = append(skipped, siteSkipReason(name, "直播", reason))
		}
		if siteFlagValue(live["hide"]) {
			skip("配置标记为隐藏（hide），未导入")
			continue
		}
		address := resolveSiteAddress(origin, firstStringField(live, "url", "api"))
		switch {
		case address == "":
			skip("缺少 url 地址")
			continue
		case strings.HasPrefix(strings.ToLower(address), "proxy://"):
			skip("proxy 直播需要 TVBox spider jar/本地代理，无法导入")
			continue
		case !isHTTPOrigin(address):
			skip("url 不是 http(s) 播放列表地址，无法导入")
			continue
		case isLocalOrPrivateAddress(address):
			skip("url 指向本地或内网地址，无法导入")
			continue
		}
		address = punycodeAddress(address)
		if seen[address] {
			continue
		}
		seen[address] = true
		if len(importable) >= tvBoxMaxLives {
			skip(fmt.Sprintf("直播源过多（上限 %d 个），未导入", tvBoxMaxLives))
			continue
		}
		epg := resolveSiteAddress(origin, firstStringField(live, "epg"))
		if isHTTPOrigin(epg) {
			epg = punycodeAddress(epg)
		} else {
			epg = ""
		}
		importable = append(importable, convertedLive{
			Name: name,
			URL:  address,
			EPG:  epg,
			UA:   firstStringField(live, "ua", "userAgent", "user-agent"),
		})
	}
	return importable, skipped
}

// parseTVBoxWarehouses 解析多仓 urls 数组（{name,url} 对象或
// 裸地址字符串），只收 http(s) 地址，相对地址按配置地址补全。
func parseTVBoxWarehouses(urls []any, origin string) []convertedWarehouse {
	warehouses := []convertedWarehouse{}
	seen := map[string]bool{}
	for _, item := range urls {
		name, address := "", ""
		switch typed := item.(type) {
		case map[string]any:
			name = cleanSourceName(firstStringField(typed, "name", "key"))
			address = firstStringField(typed, "url", "api", "address")
		case string:
			address = strings.TrimSpace(typed)
		}
		address = punycodeAddress(resolveSiteAddress(origin, address))
		if !isHTTPOrigin(address) || seen[address] {
			continue
		}
		seen[address] = true
		if name == "" {
			if parsed, err := url.Parse(address); err == nil {
				name = parsed.Hostname()
			}
		}
		warehouses = append(warehouses, convertedWarehouse{Name: name, URL: address})
	}
	return warehouses
}

// siteFlagValue 读 TVBox 布尔式字段（hide 等）：1/"1"/true 为真。
func siteFlagValue(value any) bool {
	switch typed := value.(type) {
	case bool:
		return typed
	case float64:
		return typed != 0
	case string:
		text := strings.TrimSpace(strings.ToLower(typed))
		return text == "1" || text == "true"
	default:
		return false
	}
}

// extractJSONObjectText 截取文本里第一个 { 到最后一个 }（或
// [ 到 ]），给带说明文字的配置兜底；没有成对括号返回空串。
func extractJSONObjectText(text string) string {
	start := strings.IndexAny(text, "{[")
	if start < 0 {
		return ""
	}
	end := strings.LastIndexAny(text, "}]")
	if end <= start {
		return ""
	}
	return text[start : end+1]
}

// decodeBase64Config 识别 base64 编码的 TVBox 配置：整段文本
// （去空白）能 base64 解码且解出带 sites/lives/urls 的 JSON
// 对象才算，避免把普通文本误判。
func decodeBase64Config(text string) ([]byte, bool) {
	compact := strings.Join(strings.Fields(text), "")
	if len(compact) < 16 {
		return nil, false
	}
	for _, encoding := range []*base64.Encoding{
		base64.StdEncoding, base64.RawStdEncoding,
		base64.URLEncoding, base64.RawURLEncoding,
	} {
		decoded, err := encoding.DecodeString(compact)
		if err != nil || !utf8.Valid(decoded) {
			continue
		}
		trimmed := strings.TrimSpace(strings.TrimPrefix(string(decoded), "\ufeff"))
		if !strings.HasPrefix(trimmed, "{") {
			continue
		}
		var config map[string]any
		if json.Unmarshal([]byte(cleanTolerantJSON(trimmed)), &config) == nil && isTVBoxConfig(config) {
			return decoded, true
		}
	}
	return nil, false
}

// punycodeHost 把中文等 IDN 域名转 ASCII punycode；纯 ASCII
// 或转换失败返回空串（调用方保留原样）。
func punycodeHost(host string) string {
	ascii := true
	for _, char := range host {
		if char > 127 {
			ascii = false
			break
		}
	}
	if ascii || host == "" {
		return ""
	}
	converted, err := idna.Lookup.ToASCII(host)
	if err != nil || converted == "" {
		return ""
	}
	return converted
}

// punycodeAddress 把地址里的 IDN 域名转 punycode，其余部分
// 原样保留；非 http(s) 或纯 ASCII 地址直接返回。
func punycodeAddress(address string) string {
	parsed, err := url.Parse(strings.TrimSpace(address))
	if err != nil || parsed.Host == "" {
		return address
	}
	ascii := punycodeHost(parsed.Hostname())
	if ascii == "" {
		return address
	}
	if port := parsed.Port(); port != "" {
		parsed.Host = net.JoinHostPort(ascii, port)
	} else {
		parsed.Host = ascii
	}
	return parsed.String()
}

func countConvertible(entries []convertedEntry) int {
	count := 0
	for _, entry := range entries {
		if entry.pkg != nil || entry.remote != nil {
			count++
		}
	}
	return count
}

// isTVBoxSiteLike 判断 JSON 对象是否像 TVBox 站点（带 type，或
// api 指向 .js/.py 文件 / csp_ 爬虫类），区别于裸 CMS 配置。
func isTVBoxSiteLike(entry map[string]any) bool {
	if _, hasType := entry["type"]; hasType {
		return true
	}
	api := firstStringField(entry, "api", "url")
	return strings.HasPrefix(api, "csp_") || urlPathExtension(api) == ".js" || urlPathExtension(api) == ".py"
}

// tvBoxSitePlan 是单个站点的分类结果：cms 非空时生成 CMS 包，
// 否则 entry 直接给出 remote/skipped。
type tvBoxSitePlan struct {
	entry convertedEntry
	jar   *struct {
		name       string
		className  string
		jarAddress string
		jarMD5     string
		extend     string
		siteKey    string
		searchable int
		filterable int
	}
	cms *struct {
		name       string
		api        string
		headers    map[string]string
		categories []Category
		search     bool
	}
}

// convertTVBoxSitesDetailed 把 TVBox sites 逐个分类：CMS（type
// 0/1）直接生成模块包，JS/PY 站点（type 3 的 .js/.py 文件、
// drpy 引擎+ext 规则文件等）标为 remote 待下载源文件转换，
// JAR 爬虫/T4/本地代理等无法转换的给出 skipped 原因。顺序与
// sites 一致，重复站点（同接口/同文件同 ext）静默合并。
func convertTVBoxSitesDetailed(sites []any, origin, spiderJar string) ([]convertedEntry, error) {
	plans := []tvBoxSitePlan{}
	seen := map[string]bool{}
	convertible := 0
	for _, item := range sites {
		site, ok := item.(map[string]any)
		if !ok {
			continue
		}
		plan, identity := classifyTVBoxSite(site, origin, spiderJar)
		if identity != "" {
			if seen[identity] {
				continue
			}
			seen[identity] = true
		}
		if plan.cms != nil || plan.jar != nil || plan.entry.remote != nil {
			convertible++
		}
		plans = append(plans, plan)
	}
	if convertible > cmsBatchMaxSites {
		return nil, fmt.Errorf("站点过多（%d 个，上限 %d），请拆分订阅后导入", convertible, cmsBatchMaxSites)
	}
	note := ""
	if len(sites) > 1 {
		note = fmt.Sprintf("TVBox 配置共 %d 个站点，本次全部安装其中可转换的（CMS/JS/PY/JAR），无法转换的在确认页列明原因；", len(sites))
	}
	entries := make([]convertedEntry, 0, len(plans))
	for _, plan := range plans {
		if plan.jar != nil {
			manifest, code, err := convertJarSite(plan.jar.name, plan.jar.className, plan.jar.jarAddress, plan.jar.jarMD5, plan.jar.extend, plan.jar.siteKey, plan.jar.searchable, plan.jar.filterable)
			if err == nil {
				var pkg []byte
				pkg, err = zipModulePackage(manifest, code)
				if err == nil {
					entries = append(entries, convertedEntry{pkg: pkg})
					continue
				}
			}
			entries = append(entries, convertedEntry{skipped: siteSkipReason(plan.jar.name, "JAR", err.Error())})
			continue
		}
		if plan.cms == nil {
			entries = append(entries, plan.entry)
			continue
		}
		pkg, err := buildCMSModuleSearchFrom(plan.cms.name, plan.cms.api, note, plan.cms.headers, plan.cms.categories, plan.cms.search, "tvbox")
		if err != nil {
			entries = append(entries, convertedEntry{skipped: siteSkipReason(plan.cms.name, "CMS", err.Error())})
			continue
		}
		entries = append(entries, convertedEntry{pkg: pkg})
	}
	return entries, nil
}

// classifyTVBoxSite 分类单个站点，identity 是去重键（空表示不去重，
// 如 skipped 条目各自保留原因）。
func classifyTVBoxSite(site map[string]any, origin, spiderJar string) (tvBoxSitePlan, string) {
	name := cleanSourceName(firstStringField(site, "name", "key"))
	api := resolveSiteAddress(origin, firstStringField(site, "api", "url"))
	siteType := siteTypeValue(site["type"])
	searchable := siteSearchableValue(site)
	extText, extAddress := siteExtValue(site, origin)
	skip := func(kind, reason string) (tvBoxSitePlan, string) {
		return tvBoxSitePlan{entry: convertedEntry{skipped: siteSkipReason(name, kind, reason)}}, ""
	}
	remote := func(kind, address, ext string) (tvBoxSitePlan, string) {
		if isLocalOrPrivateAddress(address) {
			return skip(strings.ToUpper(kind), "源文件指向本地或内网地址（TVBox 本地代理），无法转换")
		}
		siteName := name
		if siteName == "" {
			siteName = originFileName(address)
		}
		address = punycodeAddress(address)
		return tvBoxSitePlan{entry: convertedEntry{remote: &remoteConvertedSite{
			name: siteName, kind: kind, address: address, ext: ext, searchable: searchable,
			convertedFrom: "tvbox",
		}}}, kind + "\x00" + address + "\x00" + ext
	}

	if siteFlagValue(site["hide"]) {
		return skip(siteKindLabel(siteType), "配置标记为隐藏（hide），未导入")
	}

	// drpy 形态：api 是引擎 .js（或 csp_ 类），真正的规则/源在
	// ext 文件里。CMS 站点（type 0/1）的 ext 是分类/请求头，不走这里。
	if siteType != 0 && siteType != 1 {
		switch urlPathExtension(extAddress) {
		case ".js":
			return remote("js", extAddress, "")
		case ".py":
			return remote("py", extAddress, "")
		}
	}
	// ext 是普通地址（配置直链）时把补全后的地址传给源 init。
	extParam := extText
	if extAddress != "" {
		extParam = punycodeAddress(extAddress)
	}
	switch urlPathExtension(api) {
	case ".js":
		return remote("js", api, extParam)
	case ".py":
		return remote("py", api, extParam)
	}

	isCMS := siteType == 0 || siteType == 1 ||
		(site["type"] == nil && (strings.Contains(api, "provide/vod") || strings.Contains(api, "ac="))) ||
		strings.Contains(api, "provide/vod")
	if isCMS {
		if !strings.Contains(api, "://") {
			return skip("CMS", "api 不是 http(s) 接口地址")
		}
		if isLocalOrPrivateAddress(api) {
			return skip("CMS", "api 指向本地或内网地址，无法转换")
		}
		normalized, _, _, err := normalizeCMSAPI(api)
		if err != nil {
			return skip("CMS", err.Error())
		}
		headers, categories := parseSiteExt(site)
		if siteHeaders := headerMapField(site); len(siteHeaders) > 0 {
			headers = siteHeaders
		}
		if categories == nil {
			categories = categoriesField(site)
		}
		plan := tvBoxSitePlan{}
		plan.cms = &struct {
			name       string
			api        string
			headers    map[string]string
			categories []Category
			search     bool
		}{name: name, api: api, headers: headers, categories: categories, search: searchable != 0}
		return plan, "cms\x00" + normalized
	}

	// JAR 爬虫：api 是 csp_ 类名（或 type 3 裸类名），jar 地址
	// 取站点 jar 字段、其次配置顶层 spider。安卓可装（运行时
	// DexClassLoader 加载），非安卓逐项标注跳过。
	jarClass := jarClassName(api)
	siteJar := firstStringField(site, "jar")
	if jarClass != "" && (strings.HasPrefix(api, "csp_") || siteJar != "" || siteType == 3) {
		if !jarRuntimeSupported {
			return skip("JAR", fmt.Sprintf("JAR 爬虫（%s）仅安卓版支持，当前平台跳过", Truncate(api, 48)))
		}
		jarAddress, jarMD5 := parseSpiderJarField(siteJar, origin)
		if jarAddress == "" {
			jarAddress, jarMD5 = parseSpiderJarField(spiderJar, origin)
		}
		if jarAddress == "" {
			return skip("JAR", fmt.Sprintf("JAR 爬虫（%s）缺少可用的 spider jar 地址（配置 spider/站点 jar 为空或指向本地内网）", Truncate(api, 48)))
		}
		plan := tvBoxSitePlan{}
		plan.jar = &struct {
			name       string
			className  string
			jarAddress string
			jarMD5     string
			extend     string
			siteKey    string
			searchable int
			filterable int
		}{name: name, className: jarClass, jarAddress: jarAddress, jarMD5: jarMD5, extend: extParam, siteKey: firstStringField(site, "key"), searchable: searchable, filterable: map[bool]int{true: 1, false: 0}[siteFlagValue(site["filterable"])]}
		return plan, "jar\x00" + jarAddress + "\x00" + jarClass + "\x00" + extParam + "\x00" + firstStringField(site, "key") + "\x00" + jarMD5 + "\x00" + name
	}

	switch {
	case api == "":
		return skip(siteKindLabel(siteType), "缺少 api 地址")
	case siteJar != "":
		return skip("JAR", "站点带 jar 字段但 api 不是爬虫类名，无法转换")
	case siteType == 4:
		return skip("T4", "T4 远程爬虫接口不支持转换")
	case isLocalOrPrivateAddress(api):
		return skip(siteKindLabel(siteType), "api 指向本地或内网地址（TVBox 本地代理），无法转换")
	case siteType == 3 && isHTTPOrigin(api):
		// 无扩展名的 type 3 接口：可能是 JS/PY 文件直链，下载后
		// 按内容识别，识别不了再在确认页标注原因。
		return remote("auto", api, extParam)
	case siteType == 3:
		return skip("JAR", fmt.Sprintf("爬虫类名（%s）无法识别，跳过", Truncate(api, 48)))
	case siteType >= 0:
		return skip(siteKindLabel(siteType), fmt.Sprintf("不支持的站点类型 type=%d", siteType))
	default:
		return skip("未知", "无法识别站点类型（无 type 且 api 不是 CMS/JS/PY 地址）")
	}
}

func siteKindLabel(siteType int) string {
	switch siteType {
	case 0, 1:
		return "CMS"
	case 3:
		return "JS/PY"
	case 4:
		return "T4"
	default:
		return "未知"
	}
}

func siteSkipReason(name, kind, reason string) string {
	if name == "" {
		name = "未命名站点"
	}
	return fmt.Sprintf("%s（%s）：%s", name, kind, reason)
}

// siteExtValue 取站点的 ext/extend：extText 是传给源 init 的参数
// 文本（字符串原样，对象/数组序列化为 JSON），extAddress 是 ext
// 本身为 http(s) 地址时的解析后地址（相对订阅地址补全）。
func siteExtValue(site map[string]any, origin string) (extText, extAddress string) {
	value, found := site["ext"]
	if !found {
		value = site["extend"]
	}
	switch typed := value.(type) {
	case string:
		extText = strings.TrimSpace(typed)
	case map[string]any, []any:
		if encoded, err := json.Marshal(typed); err == nil {
			extText = string(encoded)
		}
	case float64, bool:
		extText = fmt.Sprint(typed)
	}
	if extText != "" {
		if resolved := resolveSiteAddress(origin, extText); isHTTPOrigin(resolved) && !strings.ContainsAny(extText, " \t\n") {
			extAddress = resolved
		}
	}
	return extText, extAddress
}

// resolveSiteAddress 把订阅里的相对 api/ext 按订阅地址补全；
// origin 不是 http(s)（本地文件导入）时原样返回。只补全路径
// 形态（./、../、/ 开头、含 / 或 .js/.py 结尾），csp_ 类名与
// ext token 这类裸字符串不能误补成 URL。
func resolveSiteAddress(origin, address string) string {
	address = strings.TrimSpace(address)
	if address == "" || isHTTPOrigin(address) || !isHTTPOrigin(origin) {
		return address
	}
	if !strings.HasPrefix(address, "./") && !strings.HasPrefix(address, "../") &&
		!strings.HasPrefix(address, "/") && !strings.Contains(address, "/") &&
		urlPathExtension(address) != ".js" && urlPathExtension(address) != ".py" {
		return address
	}
	base, err := url.Parse(origin)
	if err != nil {
		return address
	}
	relative, err := url.Parse(address)
	if err != nil {
		return address
	}
	return base.ResolveReference(relative).String()
}

// urlPathExtension 返回地址路径的扩展名（小写，含点），忽略查询串。
func urlPathExtension(address string) string {
	if parsed, err := url.Parse(strings.TrimSpace(address)); err == nil && parsed.Path != "" {
		return strings.ToLower(path.Ext(parsed.Path))
	}
	return ""
}

// isLocalOrPrivateAddress 判断地址是否指向本地/内网（字面 IP 与
// localhost 类主机名）。订阅里的这类站点依赖 TVBox 本地代理
// 服务，本机没有对应服务，且下载源文件时不应打内网。
func isLocalOrPrivateAddress(address string) bool {
	parsed, err := url.Parse(strings.TrimSpace(address))
	if err != nil || parsed.Host == "" {
		return false
	}
	host := strings.ToLower(parsed.Hostname())
	if host == "localhost" || strings.HasSuffix(host, ".local") || strings.HasSuffix(host, ".lan") ||
		strings.HasSuffix(host, ".internal") || strings.HasSuffix(host, ".home") {
		return true
	}
	if ip, err := netip.ParseAddr(host); err == nil {
		return ip.IsLoopback() || ip.IsPrivate() || ip.IsLinkLocalUnicast() ||
			ip.IsLinkLocalMulticast() || ip.IsUnspecified() || ip.IsMulticast()
	}
	return false
}

// siteSearchableValue 读站点 searchable 字段：未标注返回 -1，
// 0 不可搜索，1/2 可搜索（2 为仅快速搜索，本应用按可搜索处理）。
func siteSearchableValue(site map[string]any) int {
	value, found := site["searchable"]
	if !found {
		return -1
	}
	switch typed := value.(type) {
	case float64:
		return int(typed)
	case string:
		if number, err := strconv.Atoi(strings.TrimSpace(typed)); err == nil {
			return number
		}
	case bool:
		if typed {
			return 1
		}
		return 0
	}
	return -1
}

func siteTypeValue(value any) int {
	switch typed := value.(type) {
	case float64:
		return int(typed)
	case string:
		number, _ := strconv.Atoi(strings.TrimSpace(typed))
		return number
	default:
		return -1
	}
}

func firstStringField(entry map[string]any, keys ...string) string {
	for _, key := range keys {
		if value, ok := entry[key].(string); ok && strings.TrimSpace(value) != "" {
			return strings.TrimSpace(value)
		}
	}
	return ""
}

func headerMapField(entry map[string]any) map[string]string {
	for _, key := range []string{"headers", "header"} {
		switch value := entry[key].(type) {
		case map[string]any:
			headers := map[string]string{}
			for name, item := range value {
				if text, ok := item.(string); ok && text != "" {
					headers[name] = text
				}
			}
			if len(headers) > 0 {
				return headers
			}
		case string:
			var headers map[string]string
			if json.Unmarshal([]byte(value), &headers) == nil && len(headers) > 0 {
				return headers
			}
		}
	}
	return nil
}

func categoriesField(entry map[string]any) []Category {
	if text := firstStringField(entry, "categories", "category", "class"); text != "" {
		return parseCategoryPairs(text)
	}
	return nil
}

// parseSiteExt 解析 TVBox CMS 站点的 ext：分类串「电影$1#剧集$2」或 JSON。
func parseSiteExt(site map[string]any) (map[string]string, []Category) {
	switch ext := site["ext"].(type) {
	case string:
		trimmed := strings.TrimSpace(ext)
		if strings.HasPrefix(trimmed, "{") {
			var decoded map[string]any
			if json.Unmarshal([]byte(cleanTolerantJSON(trimmed)), &decoded) == nil {
				return headerMapField(decoded), categoriesField(decoded)
			}
			return nil, nil
		}
		return nil, parseCategoryPairs(trimmed)
	case map[string]any:
		return headerMapField(ext), categoriesField(ext)
	default:
		return nil, nil
	}
}

func parseCategoryPairs(text string) []Category {
	categories := []Category{}
	for _, pair := range strings.Split(text, "#") {
		name, id, found := strings.Cut(strings.TrimSpace(pair), "$")
		if !found || strings.TrimSpace(name) == "" {
			continue
		}
		categories = append(categories, Category{ID: strings.TrimSpace(id), Name: strings.TrimSpace(name)})
	}
	if len(categories) == 0 {
		return nil
	}
	return categories
}

// cleanTolerantJSON 去掉 TVBox 订阅常见的注释与尾随逗号（字符串内不处理）。
func cleanTolerantJSON(text string) string {
	var builder strings.Builder
	inString := false
	escaped := false
	for index := 0; index < len(text); index++ {
		char := text[index]
		if inString {
			builder.WriteByte(char)
			if escaped {
				escaped = false
			} else if char == '\\' {
				escaped = true
			} else if char == '"' {
				inString = false
			}
			continue
		}
		if char == '"' {
			inString = true
			builder.WriteByte(char)
			continue
		}
		if char == '/' && index+1 < len(text) && text[index+1] == '/' {
			for index < len(text) && text[index] != '\n' {
				index++
			}
			if index < len(text) {
				builder.WriteByte('\n')
			}
			continue
		}
		if char == '/' && index+1 < len(text) && text[index+1] == '*' {
			index += 2
			for index+1 < len(text) && !(text[index] == '*' && text[index+1] == '/') {
				index++
			}
			index++
			continue
		}
		if char == ',' {
			rest := strings.TrimSpace(text[index+1:])
			if strings.HasPrefix(rest, "}") || strings.HasPrefix(rest, "]") {
				continue
			}
		}
		builder.WriteByte(char)
	}
	return builder.String()
}

// convertedSourceWrapper 是转换模块的 main.js 模板，__CONFIG_JSON__
// 在转换时替换为内嵌配置（kind/name/api/原源码/静态域名）。
const convertedSourceWrapper = `// 由映果转换安装生成：把 JS 爬虫 / DRpy 规则 / MacCMS 源适配成 guo 模块。
// 原源码内嵌在 __config.source 里，运行时以桥接全局（request/pdfa/CryptoJS 等）执行。
var __config = __CONFIG_JSON__;
var __global = this || {};
var __PC_UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36";
var __MOBILE_UA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1";

function __str(value) {
  if (value === undefined || value === null) return "";
  return String(value);
}
function __trim(value) { return __str(value).replace(/^\s+|\s+$/g, ""); }
function __isObject(value) { return !!value && typeof value === "object" && !Array.isArray(value); }
function __parseMaybeJSON(value) {
  if (typeof value !== "string") return value;
  var text = __trim(value);
  if (!text) return value;
  if (text.charAt(0) === "{" || text.charAt(0) === "[") {
    try { return JSON.parse(text); } catch (e) { return value; }
  }
  return value;
}
function __stripHTML(text) {
  return __str(text)
    .replace(/<br\s*\/?>/gi, "\n")
    .replace(/<\/p>/gi, "\n")
    .replace(/<[^>]+>/g, "")
    .replace(/&nbsp;/gi, " ")
    .replace(/&amp;/gi, "&")
    .replace(/&lt;/gi, "<")
    .replace(/&gt;/gi, ">")
    .replace(/&quot;/gi, '"')
    .replace(/&#39;|&apos;/gi, "'")
    .replace(/[ \t]+\n/g, "\n")
    .replace(/\n{3,}/g, "\n\n")
    .replace(/^\s+|\s+$/g, "");
}
function __absURL(base, ref) {
  ref = __trim(ref);
  if (!ref) return "";
  if (/^https?:\/\//i.test(ref) || /^data:/i.test(ref)) return ref;
  if (ref.indexOf("//") === 0) return "https:" + ref;
  if (/^[a-z][a-z0-9+.-]*:/i.test(ref)) return ref;
  if (base) {
    try { return host.resolveUrl(base, ref); } catch (e) { return ref; }
  }
  return ref;
}
function __hostname(rawURL) {
  try { return __str(host.parseUrl(__str(rawURL)).hostname).toLowerCase(); }
  catch (e) { return ""; }
}
function __staticAllowed(hostname) {
  var hosts = __config.staticHosts || [];
  for (var i = 0; i < hosts.length; i++) {
    var pattern = __str(hosts[i]).toLowerCase();
    if (pattern === hostname) return true;
    if (pattern.indexOf("*.") === 0) {
      var suffix = pattern.slice(1);
      if (hostname.length > suffix.length && hostname.slice(hostname.length - suffix.length) === suffix) return true;
    }
  }
  return false;
}
// 动态域名兜底：静态清单没覆盖的公网域名，请求前用 script 模式注册。
// 注册本身由宿主校验（公网域名、非 IP、非保留后缀、数量上限、公网 IP 直连校验）。
function __ensureHost(rawURL) {
  var hostname = __hostname(rawURL);
  if (!hostname || __staticAllowed(hostname)) return;
  if (typeof host.setDynamicHosts !== "function") return;
  try {
    var current = host.dynamicHosts() || [];
    for (var i = 0; i < current.length; i++) {
      if (current[i] === hostname) return;
      // includeSubdomains 已开启：已注册域名的子域名不用重复注册
      if (hostname.length > current[i].length &&
          hostname.slice(hostname.length - current[i].length - 1) === "." + current[i]) return;
    }
    var next = current.slice();
    next.push(hostname);
    while (next.length > 8) next.shift();
    host.setDynamicHosts(next);
  } catch (e) {
    // 注册失败（IP、保留后缀、已被其他站源静态声明等）时不吞掉请求：
    // 继续走 host.fetch，由宿主给出明确的白名单错误。
  }
}

var __defaultHeaders = {};
function __mergeHeaders(target, source) {
  if (!source) return target;
  if (typeof source === "string") source = __parseMaybeJSON(source);
  if (!__isObject(source)) return target;
  for (var key in source) {
    if (Object.prototype.hasOwnProperty.call(source, key) && source[key] !== undefined && source[key] !== null) {
      target[key] = __str(source[key]);
    }
  }
  return target;
}
function __headerValue(headers, name) {
  var lower = name.toLowerCase();
  for (var key in headers) {
    if (key.toLowerCase() === lower) return headers[key];
  }
  return "";
}
function __flattenHeaders(raw) {
  var out = {};
  if (!raw) return out;
  for (var key in raw) {
    if (!Object.prototype.hasOwnProperty.call(raw, key)) continue;
    var value = raw[key];
    out[key] = Array.isArray(value) ? value.join(", ") : __str(value);
    out[key.toLowerCase()] = out[key];
  }
  return out;
}

// request(url, options)：Gnoix spider 与 DRpy 共用的同步请求桥。
// 返回可当字符串用的响应对象（toString/valueOf 为正文），带 text/body/content/status/headers/url。
// options.withHeaders 时按 DRpy 约定返回 JSON 字符串 {content, headers}。
function __request(rawURL, options) {
  options = options || {};
  var url = __trim(rawURL);
  var method = __str(options.method || "GET").toUpperCase();
  var headers = {};
  __mergeHeaders(headers, __defaultHeaders);
  __mergeHeaders(headers, options.headers || options.header);
  var payload = options.body !== undefined && options.body !== null && options.body !== ""
    ? options.body : options.data;
  var body = undefined;
  if (payload !== undefined && payload !== null && payload !== "") {
    if (typeof payload === "object") {
      var contentType = __headerValue(headers, "content-type").toLowerCase();
      if (contentType.indexOf("application/x-www-form-urlencoded") >= 0) {
        var pairs = [];
        for (var key in payload) {
          if (Object.prototype.hasOwnProperty.call(payload, key)) {
            pairs.push(encodeURIComponent(key) + "=" + encodeURIComponent(__str(payload[key])));
          }
        }
        body = pairs.join("&");
      } else {
        body = JSON.stringify(payload);
        if (!contentType) headers["Content-Type"] = "application/json";
      }
    } else {
      body = __str(payload);
    }
  }
  if (options.params && __isObject(options.params)) {
    var query = [];
    for (var pkey in options.params) {
      if (Object.prototype.hasOwnProperty.call(options.params, pkey)) {
        query.push(encodeURIComponent(pkey) + "=" + encodeURIComponent(__str(options.params[pkey])));
      }
    }
    if (query.length) url += (url.indexOf("?") >= 0 ? "&" : "?") + query.join("&");
  }
  var timeoutMs = 30000;
  if (options.timeout) {
    var timeout = Number(options.timeout);
    if (timeout > 0) timeoutMs = timeout <= 180 ? timeout * 1000 : timeout;
    if (timeoutMs > 55000) timeoutMs = 55000;
  }
  var currentURL = url;
  var currentMethod = method;
  var currentBody = body;
  var cookieJar = "";
  var response = null;
  for (var hop = 0; hop <= 5; hop++) {
    __ensureHost(currentURL);
    var hopHeaders = {};
    __mergeHeaders(hopHeaders, headers);
    if (cookieJar && !__headerValue(hopHeaders, "cookie")) hopHeaders["Cookie"] = cookieJar;
    try {
      response = host.fetch({
        method: currentMethod,
        url: currentURL,
        headers: hopHeaders,
        body: currentBody,
        binary: true,
        timeoutMs: timeoutMs,
        followRedirects: false,
        noRedirect: true,
        anyStatus: true
      });
    } catch (e) {
      response = { status: 0, headers: {}, body: "", url: currentURL, error: __str(e && e.message || e) };
      break;
    }
    var status = Number(response.status || 0);
    var respHeaders = __flattenHeaders(response.headers);
    var setCookie = respHeaders["set-cookie"] || "";
    if (setCookie) {
      var first = setCookie.split(";")[0];
      if (first.indexOf("=") > 0) cookieJar = first;
    }
    if (status >= 300 && status < 400 && respHeaders["location"] && hop < 5 &&
        options.redirect !== false && options.followRedirects !== false) {
      var nextURL = __absURL(currentURL, respHeaders["location"]);
      if (__hostname(nextURL) !== __hostname(currentURL)) {
        // 跨域名重定向剥离敏感头（与宿主行为一致）
        for (var hkey in headers) {
          var lower = hkey.toLowerCase();
          if (lower === "authorization" || lower === "cookie" || lower === "proxy-authorization") delete headers[hkey];
        }
        cookieJar = "";
      }
      if (status !== 307 && status !== 308) {
        currentMethod = "GET";
        currentBody = undefined;
      }
      currentURL = nextURL;
      continue;
    }
    response = {
      status: status,
      headers: respHeaders,
      body: response.body,
      url: __str(response.url || currentURL),
      error: ""
    };
    break;
  }
  var text = "";
  if (response && response.body !== undefined && response.body !== null) {
    text = typeof response.body === "string" ? response.body : host.utf8Decode(response.body);
  }
  var result = {
    text: text,
    body: text,
    content: text,
    status: response ? Number(response.status || 0) : 0,
    code: response ? Number(response.status || 0) : 0,
    statusCode: response ? Number(response.status || 0) : 0,
    headers: response ? __flattenHeaders(response.headers) : {},
    url: response ? __str(response.url || url) : url,
    error: response ? __str(response.error) : "",
    json: function () { return JSON.parse(this.text); },
    toString: function () { return this.text; },
    valueOf: function () { return this.text; }
  };
  if (options.withHeaders) {
    return JSON.stringify({ content: text, headers: result.headers, statusCode: result.status });
  }
  return result;
}
function __fetchText(rawURL, options) {
  var response = __request(rawURL, options || {});
  if (typeof response === "string") return response;
  return response.text;
}

// ---- pdfa/pdfh/pd：基于 host.parseHtml 节点树的 CSS 选择器子集 ----
// 支持 tag、*、.class、#id、[attr]、[attr=/*=/^=/$=/~=]、后代、子代 >、
// 逗号分组、:eq(n)、:first、:last、:nth-child(n)、:contains(文本)，
// 以及 DRpy 的 && 分级与 &&Text/Html/属性 结尾。
function __nodeText(node) {
  if (!node) return "";
  if (node.text !== undefined && !node.tag) return __str(node.text);
  var out = "";
  var children = node.children || [];
  for (var i = 0; i < children.length; i++) out += __nodeText(children[i]);
  return out;
}
function __escapeAttr(value) {
  return __str(value).replace(/&/g, "&amp;").replace(/"/g, "&quot;").replace(/</g, "&lt;");
}
var __voidTags = { area: 1, base: 1, br: 1, col: 1, embed: 1, hr: 1, img: 1, input: 1, link: 1, meta: 1, param: 1, source: 1, track: 1, wbr: 1 };
function __outerHTML(node) {
  if (!node) return "";
  if (!node.tag) return __str(node.text);
  var out = "<" + node.tag;
  var attrs = node.attrs || {};
  for (var key in attrs) {
    if (Object.prototype.hasOwnProperty.call(attrs, key)) out += " " + key + '="' + __escapeAttr(attrs[key]) + '"';
  }
  out += ">";
  if (__voidTags[node.tag]) return out;
  var children = node.children || [];
  for (var i = 0; i < children.length; i++) out += __outerHTML(children[i]);
  return out + "</" + node.tag + ">";
}
function __innerHTML(node) {
  var out = "";
  var children = (node && node.children) || [];
  for (var i = 0; i < children.length; i++) out += __outerHTML(children[i]);
  return out;
}
function __flattenNodes(roots) {
  var out = [];
  function walk(node, parent) {
    if (!node || !node.tag) return;
    var entry = { node: node, parent: parent };
    out.push(entry);
    var children = node.children || [];
    for (var i = 0; i < children.length; i++) walk(children[i], entry);
  }
  for (var i = 0; i < roots.length; i++) walk(roots[i], null);
  return out;
}
function __parseCompound(text) {
  var compound = { tag: "", id: "", classes: [], attrs: [], eq: null, first: false, last: false, nthChild: null, contains: null };
  var rest = text;
  var tagMatch = rest.match(/^(\*|[a-zA-Z][a-zA-Z0-9_-]*)/);
  if (tagMatch) {
    compound.tag = tagMatch[1].toLowerCase();
    rest = rest.slice(tagMatch[1].length);
  }
  while (rest.length) {
    var m;
    if ((m = rest.match(/^\.([a-zA-Z0-9_-]+)/))) {
      compound.classes.push(m[1]);
    } else if ((m = rest.match(/^#([a-zA-Z0-9_-]+)/))) {
      compound.id = m[1];
    } else if ((m = rest.match(/^\[\s*([a-zA-Z0-9_:-]+)\s*(?:([~^$*|]?=)\s*(?:"([^"]*)"|'([^']*)'|([^\]]*)))?\s*\]/))) {
      compound.attrs.push({ name: m[1].toLowerCase(), op: m[2] || "", value: m[3] !== undefined ? m[3] : (m[4] !== undefined ? m[4] : __trim(m[5] || "")) });
    } else if ((m = rest.match(/^:eq\(\s*(-?\d+)\s*\)/))) {
      compound.eq = parseInt(m[1], 10);
    } else if ((m = rest.match(/^:nth-child\(\s*(\d+)\s*\)/))) {
      compound.nthChild = parseInt(m[1], 10);
    } else if ((m = rest.match(/^:contains\(\s*(?:"([^"]*)"|'([^']*)'|([^)]*))\)/))) {
      compound.contains = m[1] !== undefined ? m[1] : (m[2] !== undefined ? m[2] : __trim(m[3] || ""));
    } else if (rest.indexOf(":first") === 0) {
      compound.first = true;
      m = [":first"];
    } else if (rest.indexOf(":last") === 0) {
      compound.last = true;
      m = [":last"];
    } else {
      return null;
    }
    rest = rest.slice(m[0].length);
  }
  return compound;
}
function __matchCompound(entry, compound) {
  var node = entry.node;
  if (compound.tag && compound.tag !== "*" && __str(node.tag).toLowerCase() !== compound.tag) return false;
  var attrs = node.attrs || {};
  if (compound.id && __str(attrs.id) !== compound.id) return false;
  if (compound.classes.length) {
    var classes = __str(attrs["class"]).split(/\s+/);
    for (var i = 0; i < compound.classes.length; i++) {
      if (classes.indexOf(compound.classes[i]) < 0) return false;
    }
  }
  for (var a = 0; a < compound.attrs.length; a++) {
    var rule = compound.attrs[a];
    var value = attrs[rule.name];
    if (value === undefined) return false;
    value = __str(value);
    if (rule.op === "=" && value !== rule.value) return false;
    if (rule.op === "*=" && value.indexOf(rule.value) < 0) return false;
    if (rule.op === "^=" && value.indexOf(rule.value) !== 0) return false;
    if (rule.op === "$=" && value.slice(value.length - rule.value.length) !== rule.value) return false;
    if (rule.op === "~=" && value.split(/\s+/).indexOf(rule.value) < 0) return false;
    if (rule.op === "|=" && value !== rule.value && value.indexOf(rule.value + "-") !== 0) return false;
  }
  if (compound.contains !== null && __nodeText(node).indexOf(compound.contains) < 0) return false;
  if (compound.nthChild !== null) {
    if (!entry.parent) return false;
    var siblings = (entry.parent.node.children || []).filter(function (child) { return !!child.tag; });
    if (siblings[compound.nthChild - 1] !== node) return false;
  }
  return true;
}
function __selectWithin(roots, selector) {
  selector = __trim(selector);
  if (!selector) return roots.slice();
  var groups = selector.split(",");
  var matched = [];
  var seen = [];
  for (var g = 0; g < groups.length; g++) {
    var steps = [];
    var tokens = __trim(groups[g]).replace(/\s*>\s*/g, " > ").split(/\s+/);
    var combinator = " ";
    for (var t = 0; t < tokens.length; t++) {
      if (tokens[t] === ">") { combinator = ">"; continue; }
      if (!tokens[t]) continue;
      steps.push({ combinator: combinator, compound: __parseCompound(tokens[t]) });
      combinator = " ";
    }
    if (!steps.length || steps.some(function (step) { return !step.compound; })) continue;
    var entries = __flattenNodes(roots);
    var current = entries;
    for (var s = 0; s < steps.length; s++) {
      var step = steps[s];
      var pool;
      if (s === 0) {
        pool = current;
      } else if (step.combinator === ">") {
        pool = entries.filter(function (entry) { return entry.parent && current.indexOf(entry.parent) >= 0; });
      } else {
        pool = entries.filter(function (entry) {
          var parent = entry.parent;
          while (parent) {
            if (current.indexOf(parent) >= 0) return true;
            parent = parent.parent;
          }
          return false;
        });
      }
      var found = pool.filter(function (entry) { return __matchCompound(entry, step.compound); });
      if (step.compound.eq !== null) {
        var index = step.compound.eq < 0 ? found.length + step.compound.eq : step.compound.eq;
        found = index >= 0 && index < found.length ? [found[index]] : [];
      }
      if (step.compound.first) found = found.slice(0, 1);
      if (step.compound.last) found = found.slice(-1);
      current = found;
      if (!current.length) break;
    }
    for (var c = 0; c < current.length; c++) {
      if (seen.indexOf(current[c].node) < 0) {
        seen.push(current[c].node);
        matched.push(current[c].node);
      }
    }
  }
  return matched;
}
function __selectHTML(html, selector) {
  var root = host.parseHtml(__str(html));
  var parts = __str(selector).split("&&").map(function (part) { return __trim(part); }).filter(function (part) { return part !== ""; });
  if (!parts.length) return [root];
  var roots = [root];
  for (var i = 0; i < parts.length; i++) {
    roots = __selectWithin(roots, parts[i]);
    if (!roots.length) break;
  }
  return roots;
}
var __attrTail = { href: 1, src: 1, title: 1, alt: 1, value: 1, content: 1, poster: 1, action: 1, "data-original": 1, "data-src": 1, "data-url": 1, "data-id": 1 };
function __splitAttrTail(selector) {
  var parts = __str(selector).split("&&");
  if (parts.length > 1) {
    var tail = __trim(parts[parts.length - 1]);
    if (tail === "Text" || tail === "text" || tail === "Html" || tail === "html" || __attrTail[tail.toLowerCase()]) {
      return { selector: parts.slice(0, -1).join("&&"), attr: tail };
    }
  }
  return { selector: __str(selector), attr: "Text" };
}
function __pdfa(html, selector) {
  var split = __splitAttrTail(selector);
  var nodes = __selectHTML(html, split.selector);
  if (split.attr !== "Text" || __str(selector).indexOf("&&Text") >= 0) {
    return nodes.map(function (node) { return __nodeValue(node, split.attr); });
  }
  return nodes.map(function (node) { return __outerHTML(node); });
}
function __nodeValue(node, attr) {
  if (!node) return "";
  if (attr === "Text" || attr === "text") return __trim(__nodeText(node).replace(/\s+/g, " "));
  if (attr === "Html" || attr === "html") return __innerHTML(node);
  var attrs = node.attrs || {};
  if (attrs[attr] !== undefined) return __str(attrs[attr]);
  return __str(attrs[attr.toLowerCase()]);
}
function __pdfh(html, selector) {
  var split = __splitAttrTail(selector);
  var nodes = __selectHTML(html, split.selector);
  return nodes.length ? __nodeValue(nodes[0], split.attr) : "";
}
function __pd(html, selector, base) {
  var value = __trim(__pdfh(html, selector));
  if (!value || /^javascript:/i.test(value)) return "";
  return __absURL(base || __config.baseURL || "", value);
}

// ---- CryptoJS 常用子集（MD5/SHA1/SHA256/SHA512/HMAC/AES-CBC/ECB + enc）----
function __bytesToWords(bytes) {
  var words = [];
  for (var i = 0; i < bytes.length; i++) {
    words[i >>> 2] = (words[i >>> 2] || 0) | (bytes[i] << (24 - (i % 4) * 8));
  }
  return { words: words, sigBytes: bytes.length };
}
function __wordsToBytes(wordArray) {
  var bytes = [];
  var sigBytes = wordArray && wordArray.sigBytes !== undefined ? wordArray.sigBytes : 0;
  for (var i = 0; i < sigBytes; i++) {
    bytes.push(((wordArray.words[i >>> 2] || 0) >>> (24 - (i % 4) * 8)) & 0xff);
  }
  return bytes;
}
function __toBytes(value) {
  if (value === undefined || value === null) return [];
  if (typeof value === "string") return Array.prototype.slice.call(host.utf8Encode(value));
  if (Array.isArray(value)) return value.slice();
  if (value.words) return __wordsToBytes(value);
  if (value.ciphertext && value.ciphertext.words) return __wordsToBytes(value.ciphertext);
  if (typeof value.length === "number") return Array.prototype.slice.call(value);
  return [];
}
function __wordArray(bytes) {
  var converted = __bytesToWords(bytes);
  converted.toString = function (encoder) {
    return (encoder || __CryptoJS.enc.Hex).stringify(this);
  };
  converted.concat = function (other) {
    var merged = __wordsToBytes(this).concat(__toBytes(other));
    var next = __wordArray(merged);
    this.words = next.words;
    this.sigBytes = next.sigBytes;
    return this;
  };
  converted.clamp = function () { return this; };
  return converted;
}
function __sha1Bytes(bytes) {
  function rotl(x, n) { return (x << n) | (x >>> (32 - n)); }
  var data = bytes.slice();
  var bitLen = data.length * 8;
  data.push(0x80);
  while (data.length % 64 !== 56) data.push(0);
  for (var k = 7; k >= 0; k--) data.push(Math.floor(bitLen / Math.pow(2, k * 8)) & 0xff);
  var h = [0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476, 0xc3d2e1f0];
  for (var off = 0; off < data.length; off += 64) {
    var w = new Array(80);
    for (var t = 0; t < 16; t++) {
      w[t] = (data[off + t * 4] << 24) | (data[off + t * 4 + 1] << 16) | (data[off + t * 4 + 2] << 8) | data[off + t * 4 + 3];
    }
    for (t = 16; t < 80; t++) w[t] = rotl(w[t - 3] ^ w[t - 8] ^ w[t - 14] ^ w[t - 16], 1);
    var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4];
    for (t = 0; t < 80; t++) {
      var f, kk;
      if (t < 20) { f = (b & c) | ((~b) & d); kk = 0x5a827999; }
      else if (t < 40) { f = b ^ c ^ d; kk = 0x6ed9eba1; }
      else if (t < 60) { f = (b & c) | (b & d) | (c & d); kk = 0x8f1bbcdc; }
      else { f = b ^ c ^ d; kk = 0xca62c1d6; }
      var tmp = (rotl(a, 5) + f + e + kk + w[t]) | 0;
      e = d; d = c; c = rotl(b, 30); b = a; a = tmp;
    }
    h[0] = (h[0] + a) | 0; h[1] = (h[1] + b) | 0; h[2] = (h[2] + c) | 0; h[3] = (h[3] + d) | 0; h[4] = (h[4] + e) | 0;
  }
  var out = [];
  for (var i = 0; i < h.length; i++) {
    out.push((h[i] >>> 24) & 0xff, (h[i] >>> 16) & 0xff, (h[i] >>> 8) & 0xff, h[i] & 0xff);
  }
  return out;
}
function __hmac(hashBytes, blockSize, message, key) {
  var keyBytes = __toBytes(key);
  if (keyBytes.length > blockSize) keyBytes = hashBytes(keyBytes);
  while (keyBytes.length < blockSize) keyBytes.push(0);
  var inner = keyBytes.map(function (byte) { return byte ^ 0x36; }).concat(__toBytes(message));
  var outer = keyBytes.map(function (byte) { return byte ^ 0x5c; }).concat(hashBytes(inner));
  return hashBytes(outer);
}
function __pkcs7Pad(bytes, blockSize) {
  var pad = blockSize - (bytes.length % blockSize);
  var out = bytes.slice();
  for (var i = 0; i < pad; i++) out.push(pad);
  return out;
}
function __pkcs7Unpad(bytes) {
  if (!bytes.length) return bytes;
  var pad = bytes[bytes.length - 1];
  if (pad < 1 || pad > 16 || pad > bytes.length) return bytes;
  for (var i = bytes.length - pad; i < bytes.length; i++) {
    if (bytes[i] !== pad) return bytes;
  }
  return bytes.slice(0, bytes.length - pad);
}
var __CryptoJS = (function () {
  var enc = {
    Utf8: {
      parse: function (text) { return __wordArray(__toBytes(__str(text))); },
      stringify: function (wordArray) { return host.utf8Decode(new Uint8Array(__wordsToBytes(wordArray))); }
    },
    Latin1: {
      parse: function (text) {
        var bytes = [];
        text = __str(text);
        for (var i = 0; i < text.length; i++) bytes.push(text.charCodeAt(i) & 0xff);
        return __wordArray(bytes);
      },
      stringify: function (wordArray) {
        return __wordsToBytes(wordArray).map(function (byte) { return String.fromCharCode(byte); }).join("");
      }
    },
    Hex: {
      parse: function (text) { return __wordArray(Array.prototype.slice.call(host.hexDecode(__trim(text)))); },
      stringify: function (wordArray) { return host.hexEncode(new Uint8Array(__wordsToBytes(wordArray))); }
    },
    Base64: {
      parse: function (text) { return __wordArray(Array.prototype.slice.call(host.base64Decode(__trim(text)))); },
      stringify: function (wordArray) { return host.base64Encode(new Uint8Array(__wordsToBytes(wordArray))); }
    }
  };
  enc.Base64url = enc.Base64;
  function hashWordArray(bytes) { return __wordArray(bytes); }
  var modeCBC = { __mode: "CBC" };
  var modeECB = { __mode: "ECB" };
  var padPkcs7 = { __pad: "Pkcs7" };
  var padNone = { __pad: "NoPadding" };
  function aesCrypt(encrypt, data, key, options) {
    options = options || {};
    var keyBytes = __toBytes(key);
    var isECB = options.mode === modeECB || (options.mode && options.mode.__mode === "ECB");
    var noPad = options.pad === padNone || (options.pad && options.pad.__pad === "NoPadding");
    var ivBytes = options.iv !== undefined ? __toBytes(options.iv) : keyBytes.slice(0, 16);
    var input = encrypt ? __toBytes(data) : (typeof data === "string" ? Array.prototype.slice.call(host.base64Decode(__trim(data))) : __toBytes(data));
    if (encrypt && !noPad) input = __pkcs7Pad(input, 16);
    if (input.length % 16 !== 0) throw new Error("CryptoJS.AES 数据长度不是 16 的倍数");
    var output = [];
    var previous = ivBytes.slice(0, 16);
    for (var off = 0; off < input.length; off += 16) {
      var block = input.slice(off, off + 16);
      if (isECB) {
        var ecbOut = encrypt
          ? host.aesCbcEncrypt(new Uint8Array(keyBytes), new Uint8Array(16), new Uint8Array(block))
          : host.aesCbcDecrypt(new Uint8Array(keyBytes), new Uint8Array(16), new Uint8Array(block));
        output = output.concat(Array.prototype.slice.call(ecbOut));
      } else if (encrypt) {
        var xored = block.map(function (byte, index) { return byte ^ (previous[index] || 0); });
        var cipherBlock = Array.prototype.slice.call(host.aesCbcEncrypt(new Uint8Array(keyBytes), new Uint8Array(16), new Uint8Array(xored)));
        output = output.concat(cipherBlock);
        previous = cipherBlock;
      } else {
        var plainBlock = Array.prototype.slice.call(host.aesCbcDecrypt(new Uint8Array(keyBytes), new Uint8Array(16), new Uint8Array(block)));
        output = output.concat(plainBlock.map(function (byte, index) { return byte ^ (previous[index] || 0); }));
        previous = block;
      }
    }
    if (!encrypt && !noPad) output = __pkcs7Unpad(output);
    return output;
  }
  return {
    enc: enc,
    lib: {
      WordArray: {
        create: function (words, sigBytes) {
          var wordArray = __wordArray(__wordsToBytes({ words: words || [], sigBytes: sigBytes === undefined ? (words || []).length * 4 : sigBytes }));
          return wordArray;
        },
        random: function (count) { return __wordArray(Array.prototype.slice.call(host.randomBytes(count))); }
      },
      CipherParams: { create: function (params) { return params; } }
    },
    MD5: function (message) { return hashWordArray(Array.prototype.slice.call(host.md5(new Uint8Array(__toBytes(message))))); },
    SHA1: function (message) { return hashWordArray(__sha1Bytes(__toBytes(message))); },
    SHA256: function (message) { return hashWordArray(Array.prototype.slice.call(host.sha256(new Uint8Array(__toBytes(message))))); },
    SHA512: function (message) { return hashWordArray(Array.prototype.slice.call(host.sha512(new Uint8Array(__toBytes(message))))); },
    HmacMD5: function (message, key) {
      return hashWordArray(__hmac(function (bytes) { return Array.prototype.slice.call(host.md5(new Uint8Array(bytes))); }, 64, message, key));
    },
    HmacSHA1: function (message, key) { return hashWordArray(__hmac(__sha1Bytes, 64, message, key)); },
    HmacSHA256: function (message, key) {
      return hashWordArray(__hmac(function (bytes) { return Array.prototype.slice.call(host.sha256(new Uint8Array(bytes))); }, 64, message, key));
    },
    AES: {
      encrypt: function (data, key, options) {
        var cipherBytes = aesCrypt(true, data, key, options);
        var result = {
          ciphertext: __wordArray(cipherBytes),
          key: key,
          iv: options && options.iv,
          toString: function (encoder) {
            if (encoder) return encoder.stringify(this.ciphertext);
            return enc.Base64.stringify(this.ciphertext);
          }
        };
        return result;
      },
      decrypt: function (data, key, options) {
        return __wordArray(aesCrypt(false, data, key, options));
      }
    },
    DES: { encrypt: function () { throw new Error("CryptoJS.DES 暂不支持"); }, decrypt: function () { throw new Error("CryptoJS.DES 暂不支持"); } },
    TripleDES: { encrypt: function () { throw new Error("CryptoJS.TripleDES 暂不支持"); }, decrypt: function () { throw new Error("CryptoJS.TripleDES 暂不支持"); } },
    RC4: { encrypt: function () { throw new Error("CryptoJS.RC4 暂不支持"); }, decrypt: function () { throw new Error("CryptoJS.RC4 暂不支持"); } },
    mode: { CBC: modeCBC, ECB: modeECB, CFB: { __mode: "CFB" }, OFB: { __mode: "OFB" }, CTR: { __mode: "CTR" } },
    pad: { Pkcs7: padPkcs7, NoPadding: padNone, ZeroPadding: { __pad: "ZeroPadding" } },
    format: { OpenSSL: {}, Hex: {} }
  };
})();

// ---- 其他桥接全局 ----
function __md5Hex(text) { return host.hexEncode(host.md5(__str(text))); }
function __base64Encode(text) { return host.base64Encode(__str(text)); }
function __base64Decode(text) {
  try { return host.utf8Decode(host.base64Decode(__trim(text))); } catch (e) { return ""; }
}
function __aesDecryptBase64(cipher, key, iv) {
  try {
    var keyBytes = __toBytes(__str(key));
    var ivBytes = __toBytes(__str(iv || key));
    var data = Array.prototype.slice.call(host.base64Decode(__trim(cipher)));
    var plain = __CryptoJS.AES.decrypt({ ciphertext: __wordArray(data) }, __wordArray(keyBytes), { iv: __wordArray(ivBytes) });
    return __CryptoJS.enc.Utf8.stringify(plain);
  } catch (e) { return ""; }
}
function __atob(input) {
  var bytes = host.base64Decode(__str(input).replace(/\s/g, ""));
  var out = "";
  for (var i = 0; i < bytes.length; i++) out += String.fromCharCode(bytes[i]);
  return out;
}
function __btoa(input) {
  input = __str(input);
  var bytes = [];
  for (var i = 0; i < input.length; i++) {
    var code = input.charCodeAt(i);
    if (code > 255) throw new Error("btoa 输入含非 Latin1 字符");
    bytes.push(code);
  }
  return host.base64Encode(new Uint8Array(bytes));
}
var __storagePrefix = "converted:";
function __getItem(key) {
  var value = host.cacheGet(__storagePrefix + __str(key));
  return value === null || value === undefined ? "" : __str(value);
}
function __setItem(key, value) {
  host.cacheSet(__storagePrefix + __str(key), __str(value), 0);
}
var __local = {
  get: function (key) { return __getItem(key); },
  set: function (key, value) { __setItem(key, value); },
  delete: function (key) { host.cacheSet(__storagePrefix + __str(key), null, 0); }
};
function __cheerioLoad(html) {
  var root = host.parseHtml(__str(html));
  function wrap(nodes) {
    var result = { length: nodes.length, __nodes: nodes };
    result.each = function (callback) {
      for (var i = 0; i < nodes.length; i++) {
        if (callback.call(wrap([nodes[i]]), i, nodes[i]) === false) break;
      }
      return result;
    };
    result.text = function () { return nodes.map(function (node) { return __nodeValue(node, "Text"); }).join(""); };
    result.html = function () { return nodes.length ? __innerHTML(nodes[0]) : ""; };
    result.attr = function (name) { return nodes.length ? __nodeValue(nodes[0], name) : ""; };
    result.find = function (selector) {
      var found = [];
      nodes.forEach(function (node) {
        __selectWithin([node], selector).forEach(function (child) {
          if (child !== node && found.indexOf(child) < 0) found.push(child);
        });
      });
      return wrap(found);
    };
    result.eq = function (index) {
      var actual = index < 0 ? nodes.length + index : index;
      return wrap(actual >= 0 && actual < nodes.length ? [nodes[actual]] : []);
    };
    result.first = function () { return result.eq(0); };
    result.last = function () { return result.eq(-1); };
    result.map = function (callback) {
      return nodes.map(function (node, index) { return callback.call(wrap([node]), index, node); });
    };
    result.toArray = function () { return nodes.slice(); };
    result.get = function (index) { return nodes[index]; };
    return result;
  }
  return function (selector) {
    if (typeof selector !== "string") return wrap(selector && selector.tag ? [selector] : []);
    var parts = selector.split("&&").map(function (part) { return __trim(part); }).filter(Boolean);
    var roots = [root];
    parts.forEach(function (part) { roots = __selectWithin(roots, part); });
    return wrap(roots);
  };
}
function __require(name) {
  var key = __str(name).toLowerCase();
  if (key.indexOf("crypto-js") >= 0 || key.indexOf("cryptojs") >= 0) return __CryptoJS;
  if (key.indexOf("cheerio") >= 0) return { load: __cheerioLoad };
  if (key.indexOf("dayjs") >= 0 || key.indexOf("moment") >= 0) {
    throw new Error("转换源暂不支持 require 外部库 " + name);
  }
  throw new Error("转换源暂不支持 require 外部库 " + name);
}
var __console = {
  log: function () { try { host.log(Array.prototype.slice.call(arguments).join(" ")); } catch (e) {} },
  info: function () { __console.log.apply(null, arguments); },
  warn: function () { __console.log.apply(null, arguments); },
  error: function () { __console.log.apply(null, arguments); }
};

// ---- 源加载与候选识别 ----
var __loaded = null;
function __loadSource() {
  if (__loaded) return __loaded;
  if (__config.kind === "cms") {
    __loaded = { kind: "cms", candidate: null, origin: "cms" };
    return __loaded;
  }
  var fakeModule = { exports: {} };
  var factory;
  try {
    factory = new Function(
      "module", "exports", "host", "request", "fetch", "post", "req",
      "pdfa", "pdfh", "pd", "CryptoJS", "PC_UA", "MOBILE_UA", "IOS_UA",
      "md5", "base64Encode", "base64Decode", "aesDecrypt", "console", "print", "log",
      "atob", "btoa", "setItem", "getItem", "local", "require", "sleep",
      "urljoin", "joinUrl", "fetchCode",
      __str(__config.source) +
      "\n;return { spider: typeof spider !== 'undefined' ? spider : undefined," +
      " rule: typeof rule !== 'undefined' ? rule : undefined," +
      " exports: module.exports };"
    );
  } catch (e) {
    throw new Error("转换源脚本无法解析：" + __str(e && e.message || e));
  }
  var captured;
  try {
    captured = factory(
      fakeModule, fakeModule.exports, host, __request, __fetchText,
      function (url, options) {
        var opts = {};
        if (options) for (var key in options) opts[key] = options[key];
        opts.method = "POST";
        return __request(url, opts);
      },
      __request, __pdfa, __pdfh, __pd, __CryptoJS, __PC_UA, __MOBILE_UA, __MOBILE_UA,
      __md5Hex, __base64Encode, __base64Decode, __aesDecryptBase64, __console,
      function () { __console.log.apply(null, arguments); },
      function () { __console.log.apply(null, arguments); },
      __atob, __btoa, __setItem, __getItem, __local, __require,
      function (ms) { host.sleep(Math.min(Number(ms) || 0, 10000)); },
      __absURL, __absURL,
      function (url, options) { return __request(url, options || {}).status; }
    );
  } catch (e) {
    throw new Error("转换源脚本执行失败：" + __str(e && e.message || e));
  }
  if (!captured || typeof captured !== "object") captured = { exports: fakeModule.exports };
  if (!captured.exports || !Object.keys(captured.exports).length) captured.exports = fakeModule.exports;
  var candidates = [];
  if (captured.spider && typeof captured.spider === "object") candidates.push({ value: captured.spider, origin: "spider" });
  if (captured.rule && typeof captured.rule === "object") candidates.push({ value: captured.rule, origin: "rule" });
  if (captured.exports && typeof captured.exports === "object" && Object.keys(captured.exports).length) {
    candidates.push({ value: captured.exports, origin: "exports" });
  }
  for (var i = 0; i < candidates.length; i++) {
    var value = candidates[i].value;
    if (typeof value.categories === "function" && typeof value.catalogPage === "function") {
      __loaded = { kind: "native", candidate: value, origin: candidates[i].origin };
      return __loaded;
    }
  }
  for (var j = 0; j < candidates.length; j++) {
    var item = candidates[j].value;
    // 函数式 rule（var rule + home/category/detail 函数或 js: 字段，
    // 无一级/二级，如黄果短剧）也走 spider 适配，origin 保留 rule
    // 以便 play 按 (flag, id, flags) 调用。
    if (__hasField(item, "home") || __hasField(item, "category") || __hasField(item, "detail")) {
      __loaded = { kind: "spider", candidate: item, origin: candidates[j].origin };
      __applyRuleDefaults(item);
      return __loaded;
    }
  }
  for (var k = 0; k < candidates.length; k++) {
    var rule = candidates[k].value;
    if (rule.host !== undefined || rule.url !== undefined || rule.searchUrl !== undefined ||
        rule["一级"] !== undefined || rule["二级"] !== undefined) {
      __loaded = { kind: "rule", candidate: rule, origin: candidates[k].origin };
      __applyRuleDefaults(rule);
      return __loaded;
    }
  }
  throw new Error("未识别到 spider / rule / module.exports 源结构，无法转换");
}
function __applyRuleDefaults(rule) {
  if (rule.headers) __mergeHeaders(__defaultHeaders, rule.headers);
  if (rule.header) __mergeHeaders(__defaultHeaders, rule.header);
}
var __initialized = false;
function __ensureInit() {
  var loaded = __loadSource();
  if (!__initialized) {
    __initialized = true;
    if (loaded.candidate && __hasField(loaded.candidate, "init")) {
      try {
        __callField(loaded.candidate, "init", [__str(__config.ext)], { input: __str(__config.ext) });
      } catch (e) {
        throw new Error("转换源 init 失败：" + __str(e && e.message || e));
      }
    }
    if (loaded.candidate && loaded.kind !== "native" && loaded.kind !== "cms") {
      __runRulePreprocess(loaded.candidate);
    }
  }
  return loaded;
}

// ---- 通用数据映射 ----
function __dramaFromVod(vod, baseURL) {
  vod = __isObject(vod) ? vod : {};
  var sourceId = __str(vod.vod_id !== undefined ? vod.vod_id : (vod.id !== undefined ? vod.id : vod.url));
  var title = __trim(vod.vod_name || vod.name || vod.title || "未命名");
  var cover = __absURL(baseURL || __config.baseURL || "", __str(vod.vod_pic || vod.pic || vod.cover || vod.img || vod.image || ""));
  if (cover) __ensureHost(cover);
  var desc = __stripHTML(vod.vod_content || vod.desc || vod.intro || "");
  var extras = [];
  if (vod.vod_director) extras.push("导演：" + __stripHTML(vod.vod_director));
  if (vod.vod_actor) extras.push("主演：" + __stripHTML(vod.vod_actor));
  if (extras.length) desc = desc ? desc + "\n" + extras.join("\n") : extras.join("\n");
  var tags = [];
  if (vod.vod_year) tags.push(__str(vod.vod_year));
  if (vod.vod_area) tags.push(__str(vod.vod_area));
  if (vod.vod_class) tags.push(__str(vod.vod_class));
  var remark = __trim(vod.vod_remarks || vod.remark || vod.remarks || "");
  return {
    id: host.dramaId(sourceId),
    source: host.source,
    sourceId: sourceId,
    title: title,
    name: title,
    desc: desc,
    intro: desc,
    cover: cover,
    coverUrl: cover,
    remark: remark,
    badge: remark,
    score: __str(vod.vod_score || vod.score || ""),
    category: __str(vod.type_name || vod.category || ""),
    categoryName: __str(vod.type_name || vod.category || ""),
    releaseStatus: remark,
    tags: tags
  };
}
function __vodList(result) {
  result = __parseMaybeJSON(result);
  if (Array.isArray(result)) return result;
  if (__isObject(result)) {
    if (Array.isArray(result.list)) return result.list;
    if (Array.isArray(result.data)) return result.data;
    if (Array.isArray(result.items)) return result.items;
  }
  return [];
}
function __pageResult(result, page, baseURL) {
  result = __parseMaybeJSON(result);
  var items = __vodList(result).map(function (vod) { return __dramaFromVod(vod, baseURL); })
    .filter(function (drama) { return drama.sourceId !== ""; });
  var pageCount = __isObject(result) ? Number(result.pagecount || result.pageCount || result.totalPage || 0) : 0;
  var hasMore = pageCount > 0 ? page < pageCount : items.length >= 20;
  var warning = __isObject(result) ? __str(result.warning || "") : "";
  if (!warning && __isObject(result) && result.msg) {
    var msg = __str(result.msg);
    var code = Number(result.code);
    if (code !== 1 && msg !== "数据列表" && msg !== "成功" && msg !== "success") warning = msg;
  }
  var out = { items: items, hasMore: hasMore };
  if (warning && items.length) out.warning = warning;
  return out;
}
function __parsePlayLines(vod) {
  var fromText = __str(vod.vod_play_from || vod.play_from || "");
  var urlText = __str(vod.vod_play_url || vod.play_url || "");
  if (!urlText && Array.isArray(vod.episodes)) {
    return [{
      name: "默认线路",
      episodes: vod.episodes.map(function (episode, index) {
        if (typeof episode === "string") return { title: "第" + (index + 1) + "集", id: episode };
        return {
          title: __str(episode.title || episode.name || ("第" + (index + 1) + "集")),
          id: __str(episode.url || episode.id || episode.playUrl || "")
        };
      }).filter(function (episode) { return episode.id !== ""; })
    }];
  }
  var groups = urlText.split("$$$");
  var names = fromText.split("$$$");
  if (names.length === 1 && groups.length > 1 && fromText.indexOf(",") >= 0) names = fromText.split(",");
  var lines = [];
  groups.forEach(function (group, groupIndex) {
    var episodes = [];
    __trim(group).split("#").forEach(function (part) {
      part = __trim(part);
      if (!part) return;
      var dollar = part.indexOf("$");
      var title = dollar >= 0 ? __trim(part.slice(0, dollar)) : "";
      var id = dollar >= 0 ? __trim(part.slice(dollar + 1)) : part;
      if (!id) return;
      episodes.push({ title: title || ("第" + (episodes.length + 1) + "集"), id: id });
    });
    if (episodes.length) {
      lines.push({ name: __trim(names[groupIndex]) || ("播放源" + (groupIndex + 1)), episodes: episodes });
    }
  });
  return lines;
}
function __detailFromVod(vod, sourceId, baseURL) {
  vod = __parseMaybeJSON(vod);
  if (__isObject(vod) && Array.isArray(vod.list) && vod.list.length &&
      !vod.vod_play_url && !vod.vod_name) {
    vod = vod.list[0];
  }
  if (!__isObject(vod)) throw new Error("转换源详情为空");
  if (vod.vod_id === undefined && vod.id === undefined) vod.vod_id = sourceId;
  var drama = __dramaFromVod(vod, baseURL);
  var lines = __parsePlayLines(vod);
  lines.forEach(function (line) {
    line.episodes.forEach(function (episode) {
      if (/^https?:\/\//i.test(episode.id)) __ensureHost(episode.id);
    });
  });
  // 每条播放源一套分集：本条为 primary，其余条同集作 alt 兜底。
  var playLines = lines.map(function (line, lineIndex) {
    var chapters = line.episodes.map(function (episode, index) {
      var alt = [];
      for (var i = 0; i < lines.length && alt.length < 3; i++) {
        if (i === lineIndex) continue;
        if (lines[i].episodes[index]) alt.push({ f: lines[i].name, u: lines[i].episodes[index].id });
      }
      var key = encodeURIComponent(JSON.stringify({ f: line.name, u: episode.id, alt: alt }));
      var chapter = {
        id: host.chapterId(sourceId, key),
        source: host.source,
        title: episode.title,
        currentEpisode: index + 1
      };
      if (/^https?:\/\//i.test(episode.id) && /\.(m3u8|mp4|flv|mkv|ts|mov)(\?|#|$)/i.test(episode.id)) {
        chapter.videoUrl = episode.id;
      }
      return chapter;
    });
    return { name: line.name, chapters: chapters };
  });
  var chapters = playLines.length ? playLines[0].chapters : [];
  drama.totalEpisode = chapters.length;
  var detail = { drama: drama, chapters: chapters };
  if (playLines.length > 1) detail.lines = playLines;
  return detail;
}
function __chapterPayload(task) {
  var chapter = (task && task.chapter) || {};
  var id = __str(chapter.id);
  var marker = id.lastIndexOf(":%7B");
  if (marker >= 0) {
    try {
      var payload = JSON.parse(decodeURIComponent(id.slice(marker + 1)));
      if (payload && payload.u !== undefined) return payload;
    } catch (e) {}
  }
  return { f: "", u: __str(chapter.videoUrl || ""), alt: [] };
}
function __mediaFromPlay(result, playId) {
  result = __parseMaybeJSON(result);
  if (typeof result === "string" && __trim(result)) result = { url: __trim(result) };
  if (!__isObject(result)) throw new Error("play() 未返回播放地址");
  var url = result.url;
  var variants = [];
  if (Array.isArray(url)) {
    // TVBox 形态：[名称, 地址, 名称, 地址...] 或 [地址...]
    var urls = [];
    for (var i = 0; i < url.length; i++) {
      if (/^https?:\/\//i.test(__str(url[i]))) {
        var label = i > 0 && !/^https?:\/\//i.test(__str(url[i - 1])) ? __trim(url[i - 1]) : "";
        urls.push({ name: label, url: __str(url[i]) });
      }
    }
    url = urls.length ? urls[0].url : "";
    if (urls.length && urls[0].name && !result.name) result.name = urls[0].name;
    variants = urls.slice(1, 4);
  }
  url = __trim(url);
  if (!url) throw new Error("play() 未返回播放地址");
  var headers = {};
  __mergeHeaders(headers, result.header);
  __mergeHeaders(headers, result.headers);
  var media = { url: url };
  if (__trim(result.name)) media.name = __trim(result.name);
  var referer = __headerValue(headers, "referer") || __headerValue(headers, "referrer");
  if (referer) media.referer = referer;
  var credentials = {};
  if (__headerValue(headers, "user-agent")) credentials.userAgent = __headerValue(headers, "user-agent");
  if (__headerValue(headers, "cookie")) credentials.cookie = __headerValue(headers, "cookie");
  if (__headerValue(headers, "origin")) credentials.origin = __headerValue(headers, "origin");
  if (referer) credentials.referer = referer;
  if (Object.keys(credentials).length) media.credentials = credentials;
  if (variants.length) media.variants = variants;
  var parse = result.parse === 1 || result.parse === "1" || result.jx === 1 || result.jx === "1";
  if (parse && !/\.(m3u8|mp4|flv|mkv|ts|mov)(\?|#|$)/i.test(url)) {
    var sniffed = __sniffMediaURL(url, headers);
    if (sniffed) media.url = sniffed;
  }
  return media;
}
function __sniffMediaURL(pageURL, headers) {
  try {
    var response = __request(pageURL, { headers: headers || {} });
    var text = typeof response === "string" ? response : response.text;
    var match = text.match(/https?:\/\/[^\s"'<>\\]+\.m3u8[^\s"'<>\\]*/i) ||
      text.match(/https?:\/\/[^\s"'<>\\]+\.mp4[^\s"'<>\\]*/i);
    return match ? match[0].replace(/\\u0026/g, "&").replace(/\\\//g, "/") : "";
  } catch (e) {
    return "";
  }
}

// ---- spider / 函数式 module.exports 适配 ----
// 函数式字段（home/category/detail/search/play）可能是函数，也可能是
// js: 代码字符串（函数式 rule 的变体）；统一经 __callField 调用，
// js: 代码里 input/KEY/flag/rule 可用，结果取 setResult/VOD/VODS/input。
function __hasField(candidate, name) {
  if (!candidate) return false;
  var value = candidate[name];
  return typeof value === "function" ||
    (typeof value === "string" && __trim(value).indexOf("js:") === 0);
}
function __callField(candidate, name, args, vars) {
  var value = candidate[name];
  if (typeof value === "function") return value.apply(candidate, args || []);
  if (typeof value === "string" && __trim(value).indexOf("js:") === 0) {
    vars = vars || {};
    vars.rule = candidate;
    var output = __runRuleJS(__trim(value).slice(3), vars);
    if (output.result !== undefined) return output.result;
    if (output.VOD !== undefined && output.VOD !== null) return output.VOD;
    if (Array.isArray(output.VODS)) return { list: output.VODS };
    return output.input;
  }
  throw new Error("转换源不支持 " + name);
}
var __homeCache = null;
function __spiderHome(loaded) {
  if (__homeCache) return __homeCache;
  var cached = host.cacheGet("converted-home");
  if (cached) {
    try {
      __homeCache = JSON.parse(cached);
      return __homeCache;
    } catch (e) {}
  }
  var candidate = loaded.candidate;
  var result = {};
  if (__hasField(candidate, "home")) {
    result = __parseMaybeJSON(__callField(candidate, "home", [false], { input: __ruleHost(candidate) }));
    if (Array.isArray(result)) result = { list: result };
    if (!__isObject(result)) result = {};
  }
  if ((!result.list || !result.list.length) && __hasField(candidate, "homeVod")) {
    var homeVod = __parseMaybeJSON(__callField(candidate, "homeVod", [], { input: __ruleHost(candidate) }));
    var list = __vodList(homeVod);
    if (list.length) result.list = list;
  }
  if ((!result["class"] || !result["class"].length) && candidate.class_name && candidate.class_url) {
    var names = __str(candidate.class_name).split("&");
    var urls = __str(candidate.class_url).split("&");
    result["class"] = names.map(function (name, index) {
      return { type_id: __trim(urls[index]), type_name: __trim(name) };
    });
  }
  __homeCache = result;
  try { host.cacheSet("converted-home", JSON.stringify(result), 10 * 60 * 1000); } catch (e) {}
  return result;
}
function __categoriesFromClass(classList) {
  var categories = [];
  (classList || []).forEach(function (item) {
    if (!__isObject(item)) return;
    var id = __str(item.type_id !== undefined ? item.type_id : item.id);
    var name = __trim(item.type_name || item.name || "");
    if (name) categories.push({ id: id, name: name });
  });
  return categories;
}
function __spiderCategories(loaded) {
  var categories = __categoriesFromClass(__spiderHome(loaded)["class"]);
  if (!categories.length && loaded.candidate.class_parse !== undefined) {
    categories = __ruleCategories(loaded.candidate);
  }
  return categories.length ? categories : [{ id: "", name: "全部" }];
}
function __spiderCatalog(loaded, page, category) {
  var candidate = loaded.candidate;
  if (!category && page === 1) {
    var home = __spiderHome(loaded);
    if (home.list && home.list.length) return __pageResult({ list: home.list, pagecount: 1 }, page, __config.baseURL);
  }
  if (!__hasField(candidate, "category")) {
    // 函数式 rule 缺 category 时用一级+url 模板合成列表。
    if (candidate["一级"] !== undefined && candidate["一级"] !== "") {
      return __ruleCatalog(candidate, page, category);
    }
    if (page === 1) return __pageResult(__spiderHome(loaded), page, __config.baseURL);
    return { items: [], hasMore: false };
  }
  var tid = category;
  if (!tid) {
    var categories = __spiderCategories(loaded);
    tid = categories.length ? categories[0].id : "";
  }
  var inputURL = candidate.url ? __ruleURL(candidate, candidate.url, tid, page) : tid;
  return __pageResult(
    __callField(candidate, "category", [tid, page, false, {}], { input: inputURL }),
    page, __config.baseURL || __ruleHost(candidate));
}
function __spiderDetail(loaded, sourceId) {
  var candidate = loaded.candidate;
  if (!__hasField(candidate, "detail")) {
    if (candidate["二级"] !== undefined && candidate["二级"] !== "") {
      return __ruleDetail(candidate, sourceId);
    }
    throw new Error("转换源不支持详情");
  }
  var detailInput = __absURL((__ruleHost(candidate) || __config.baseURL || "") + "/", sourceId);
  var result = null;
  var firstError = null;
  try {
    result = __parseMaybeJSON(__callField(candidate, "detail", [sourceId], { input: detailInput }));
  } catch (e) { firstError = e; }
  function empty(value) {
    if (!value) return true;
    if (Array.isArray(value)) return !value.length;
    if (__isObject(value)) return !value.vod_play_url && !value.vod_name && !(value.list && value.list.length);
    return true;
  }
  if (empty(result) && typeof candidate.detail === "function") {
    try {
      var retry = __parseMaybeJSON(candidate.detail([sourceId]));
      if (!empty(retry)) result = retry;
    } catch (e) {
      if (!result && firstError) throw firstError;
    }
  }
  if (empty(result) && firstError) throw firstError;
  return __detailFromVod(result, sourceId, __config.baseURL);
}
function __spiderPlay(loaded, flag, playId) {
  var candidate = loaded.candidate;
  if (!__hasField(candidate, "play")) {
    if (candidate.lazy !== undefined && candidate.lazy !== "") {
      return __rulePlay(candidate, flag, playId);
    }
    return __mediaFromPlay({ parse: 0, url: playId }, playId);
  }
  var result;
  if (loaded.origin === "spider") {
    result = __callField(candidate, "play", [playId, flag], { input: playId, flag: flag });
  } else {
    // rule / exports 形态的 play(flag, id, flags)（黄果等函数式 rule）。
    result = __callField(candidate, "play", [flag || "", playId, []], { input: playId, flag: flag });
  }
  return __mediaFromPlay(result, playId);
}
function __spiderSearch(loaded, page, query) {
  var candidate = loaded.candidate;
  if (!__hasField(candidate, "search")) {
    if (candidate.searchUrl) return __ruleSearch(candidate, page, query);
    return { items: [], hasMore: false, warning: "该源不支持搜索" };
  }
  var searchInput = candidate.searchUrl
    ? __ruleURL(candidate, candidate.searchUrl, "", page, query) : query;
  var result = (typeof candidate.search === "function" && candidate.search.length >= 3)
    ? __callField(candidate, "search", [query, false, page], { input: searchInput, key: query })
    : __callField(candidate, "search", [query, page], { input: searchInput, key: query });
  return __pageResult(result, page, __config.baseURL || __ruleHost(candidate));
}

// ---- DRpy 规则适配（js: / 函数式子集；经典选择器规则明确报错）----
function __ruleHost(rule) {
  var hostValue = rule.host;
  if (typeof hostValue === "function") hostValue = hostValue();
  hostValue = __trim(hostValue);
  if (hostValue.indexOf("js:") === 0) {
    var evaluated = __runRuleJS(hostValue.slice(3), { input: "", rule: rule });
    hostValue = __trim(evaluated.input || evaluated.result || "");
  }
  return hostValue.replace(/\/+$/, "");
}
function __runRulePreprocess(rule) {
  var code = rule["预处理"];
  if (typeof code === "function") {
    code.call(rule, __ruleHost(rule));
    __applyRuleDefaults(rule);
  } else if (typeof code === "string" && __trim(code).indexOf("js:") === 0) {
    __runRuleJS(__trim(code).slice(3), { input: __ruleHost(rule), rule: rule });
    __applyRuleDefaults(rule);
  }
}
function __runRuleJS(code, vars) {
  vars = vars || {};
  var capturedResult;
  var hasResult = false;
  __global.VODS = undefined;
  __global.VOD = undefined;
  __global.classes = undefined;
  try { (0, eval)("VODS=undefined;VOD=undefined;classes=undefined;"); } catch (e) {}
  var factory = new Function(
    "input", "MY_URL", "HOST", "KEY", "flag", "rule",
    "pdfa", "pdfh", "pd", "request", "fetch", "post", "setResult",
    "CryptoJS", "md5", "base64Encode", "base64Decode", "log", "print", "setItem", "getItem", "local",
    __str(code) +
    "\n;return { input: input," +
    " VODS: typeof VODS !== 'undefined' ? VODS : undefined," +
    " VOD: typeof VOD !== 'undefined' ? VOD : undefined," +
    " classes: typeof classes !== 'undefined' ? classes : undefined };"
  );
  var rule = vars.rule || {};
  var hostValue = "";
  try { hostValue = __ruleHost(rule); } catch (e) {}
  var output = factory(
    __str(vars.input), __str(vars.input), hostValue, __str(vars.key), __str(vars.flag), rule,
    __pdfa, __pdfh,
    function (html, selector, base) { return __pd(html, selector, base || hostValue); },
    __request, __fetchText,
    function (url, options) {
      var opts = {};
      if (options) for (var key in options) opts[key] = options[key];
      opts.method = "POST";
      return __request(url, opts);
    },
    function (value) { capturedResult = value; hasResult = true; },
    __CryptoJS, __md5Hex, __base64Encode, __base64Decode,
    function () { __console.log.apply(null, arguments); },
    function () { __console.log.apply(null, arguments); },
    __setItem, __getItem, __local
  );
  output = output || {};
  output.result = hasResult ? capturedResult : undefined;
  return output;
}
function __classicError(stage) {
  return new Error("经典 DRpy 选择器规则暂不支持（" + stage + " 为选择器字符串），只支持 js: 代码或函数式规则");
}
function __ruleStageList(rule, stage, inputURL, key) {
  var stageValue = rule[stage];
  if (stageValue === "*" && stage !== "一级") stageValue = rule["一级"];
  if (typeof stageValue === "function") {
    return __vodList(stageValue(inputURL, key));
  }
  if (typeof stageValue === "string") {
    var text = __trim(stageValue);
    if (text.indexOf("js:") === 0) {
      var output = __runRuleJS(text.slice(3), { input: inputURL, key: key, rule: rule });
      if (Array.isArray(output.VODS)) return output.VODS;
      if (output.result !== undefined) return __vodList(output.result);
      if (Array.isArray(output.input)) return output.input;
      return [];
    }
    if (text) throw __classicError(stage);
  }
  if (stageValue !== undefined && stageValue !== null && stageValue !== "") throw __classicError(stage);
  throw new Error("DRpy 规则缺少" + stage + "，无法转换");
}
function __ruleCategories(rule) {
  if (rule.class_name && rule.class_url) {
    var names = __str(rule.class_name).split("&");
    var urls = __str(rule.class_url).split("&");
    var categories = names.map(function (name, index) {
      return { id: __trim(urls[index]), name: __trim(name) };
    }).filter(function (item) { return item.name; });
    if (categories.length) return categories;
  }
  var classParse = rule.class_parse;
  if (typeof classParse === "string" && __trim(classParse).indexOf("js:") === 0) {
    var output = __runRuleJS(__trim(classParse).slice(3), { input: __ruleHost(rule), rule: rule });
    var classes = output.classes || output.result || output.VODS || [];
    var parsed = __categoriesFromClass(classes);
    if (parsed.length) return parsed;
  }
  if (typeof classParse === "function") {
    var fromFunction = __categoriesFromClass(classParse(__ruleHost(rule)));
    if (fromFunction.length) return fromFunction;
  }
  if (__hasField(rule, "home")) {
    var home = __parseMaybeJSON(__callField(rule, "home", [false], { input: __ruleHost(rule) }));
    var fromHome = __categoriesFromClass(__isObject(home) ? home["class"] : []);
    if (fromHome.length) return fromHome;
  }
  return [{ id: "", name: "全部" }];
}
function __ruleURL(rule, template, category, page, key) {
  var hostValue = __ruleHost(rule);
  var url = __str(template || "");
  url = url.replace(/fyclass/g, encodeURIComponent(__str(category)));
  url = url.replace(/fypage/g, __str(page));
  url = url.replace(/fyfilter/g, "");
  if (key !== undefined) url = url.replace(/\*\*/g, encodeURIComponent(__str(key)));
  return __absURL(hostValue + "/", url);
}
function __ruleCatalog(rule, page, category) {
  if (!category && page === 1 && rule["推荐"] !== undefined && rule["推荐"] !== "") {
    try {
      var recommended = __ruleStageList(rule, "推荐", __ruleHost(rule), "");
      if (recommended.length) {
        return __pageResult({ list: recommended, pagecount: 1 }, page, __ruleHost(rule));
      }
    } catch (e) {
      if (__str(e && e.message).indexOf("经典 DRpy") < 0) throw e;
    }
  }
  var tid = category;
  if (!tid) {
    var categories = __ruleCategories(rule);
    tid = categories.length ? categories[0].id : "";
  }
  if ((rule["一级"] === undefined || rule["一级"] === "") && __hasField(rule, "category")) {
    // 缺一级时用 category 函数出列表，分类来自 class_name/class_url。
    var categoryInput = rule.url ? __ruleURL(rule, rule.url, tid, page) : tid;
    return __pageResult(
      __callField(rule, "category", [tid, page, false, {}], { input: categoryInput }),
      page, __ruleHost(rule));
  }
  var inputURL = __ruleURL(rule, rule.url, tid, page);
  var list = __ruleStageList(rule, "一级", inputURL, "");
  var result = __pageResult({ list: list }, page, __ruleHost(rule));
  result.hasMore = list.length >= 10;
  return result;
}
function __ruleSearch(rule, page, query) {
  if (rule.searchable === 0 || rule.searchable === "0") {
    return { items: [], hasMore: false, warning: "该源不支持搜索" };
  }
  if (!rule.searchUrl || rule["搜索"] === undefined || rule["搜索"] === "") {
    if (__hasField(rule, "search")) {
      var searchInput = rule.searchUrl
        ? __ruleURL(rule, rule.searchUrl, "", page, query) : query;
      var found = (typeof rule.search === "function" && rule.search.length >= 3)
        ? __callField(rule, "search", [query, false, page], { input: searchInput, key: query })
        : __callField(rule, "search", [query, page], { input: searchInput, key: query });
      return __pageResult(found, page, __ruleHost(rule));
    }
    return { items: [], hasMore: false, warning: "该源不支持搜索" };
  }
  var inputURL = __ruleURL(rule, rule.searchUrl, "", page, query);
  var list = __ruleStageList(rule, "搜索", inputURL, query);
  var result = __pageResult({ list: list }, page, __ruleHost(rule));
  result.hasMore = list.length >= 10;
  return result;
}
function __ruleDetail(rule, sourceId) {
  var hostValue = __ruleHost(rule);
  var stageValue = rule["二级"];
  if (stageValue === "*") {
    return __detailFromVod({
      vod_id: sourceId,
      vod_name: sourceId,
      vod_play_from: "默认线路",
      vod_play_url: "播放$" + sourceId
    }, sourceId, hostValue);
  }
  var inputURL = __absURL(hostValue + "/", sourceId);
  var vod = null;
  if (typeof stageValue === "function") {
    vod = __parseMaybeJSON(stageValue(inputURL));
  } else if (typeof stageValue === "string" && __trim(stageValue).indexOf("js:") === 0) {
    var output = __runRuleJS(__trim(stageValue).slice(3), { input: inputURL, rule: rule });
    vod = output.VOD || output.result || output.input;
  } else if (stageValue !== undefined && stageValue !== null && stageValue !== "") {
    throw __classicError("二级");
  } else if (__hasField(rule, "detail")) {
    vod = __parseMaybeJSON(__callField(rule, "detail", [sourceId], { input: inputURL }));
  } else {
    throw new Error("DRpy 规则缺少二级，无法转换");
  }
  return __detailFromVod(vod, sourceId, hostValue);
}
function __rulePlay(rule, flag, playId) {
  var lazy = rule.lazy;
  var inputURL = __absURL(__ruleHost(rule) + "/", playId);
  if (typeof lazy === "function") {
    return __mediaFromPlay(lazy(inputURL, flag), playId);
  }
  if (typeof lazy === "string" && __trim(lazy).indexOf("js:") === 0) {
    var output = __runRuleJS(__trim(lazy).slice(3), { input: inputURL, flag: flag, rule: rule });
    var result = output.result !== undefined ? output.result : output.input;
    return __mediaFromPlay(result, playId);
  }
  if (typeof lazy === "string" && __trim(lazy)) throw __classicError("lazy");
  if (__hasField(rule, "play")) {
    return __mediaFromPlay(
      __callField(rule, "play", [flag || "", playId, []], { input: playId, flag: flag }),
      playId);
  }
  return __mediaFromPlay({ parse: rule.play_parse ? 1 : 0, url: inputURL }, playId);
}

// ---- MacCMS 适配（JSON type 1 / XML type 0 均支持）----
function __cmsXMLText(value) {
  var text = __str(value);
  var cdata = text.match(/^\s*<!\[CDATA\[([\s\S]*?)\]\]>\s*$/);
  if (cdata) return __trim(cdata[1]);
  return __stripHTML(text);
}
function __cmsXMLField(block, tag) {
  var match = block.match(new RegExp("<" + tag + "(?:\\s[^>]*)?>([\\s\\S]*?)</" + tag + ">", "i"));
  return match ? __cmsXMLText(match[1]) : "";
}
function __cmsParseXML(text) {
  var data = { list: [], "class": [], pagecount: 0 };
  var listMatch = text.match(/<list\b([^>]*)>/i);
  if (listMatch) {
    var pageCount = listMatch[1].match(/pagecount\s*=\s*["']?(\d+)/i);
    if (pageCount) data.pagecount = Number(pageCount[1]) || 0;
  }
  var tyPattern = /<ty\b[^>]*\bid\s*=\s*["']?([^"'\s>]+)["']?[^>]*>([\s\S]*?)<\/ty>/gi;
  var ty;
  while ((ty = tyPattern.exec(text)) !== null) {
    data["class"].push({ type_id: ty[1], type_name: __cmsXMLText(ty[2]) });
  }
  var videoPattern = /<video\b[^>]*>([\s\S]*?)<\/video>/gi;
  var video;
  while ((video = videoPattern.exec(text)) !== null) {
    var block = video[1];
    var playFrom = [];
    var playURL = [];
    var ddPattern = /<dd\b[^>]*\bflag\s*=\s*["']([^"']*)["'][^>]*>([\s\S]*?)<\/dd>/gi;
    var dd;
    while ((dd = ddPattern.exec(block)) !== null) {
      playFrom.push(dd[1]);
      playURL.push(__cmsXMLText(dd[2]));
    }
    if (!playURL.length) {
      var dl = __cmsXMLField(block, "dl");
      if (dl) { playFrom.push("默认线路"); playURL.push(dl); }
    }
    data.list.push({
      vod_id: __cmsXMLField(block, "id"),
      type_id: __cmsXMLField(block, "tid"),
      vod_name: __cmsXMLField(block, "name"),
      type_name: __cmsXMLField(block, "type"),
      vod_pic: __cmsXMLField(block, "pic"),
      vod_lang: __cmsXMLField(block, "lang"),
      vod_area: __cmsXMLField(block, "area"),
      vod_year: __cmsXMLField(block, "year"),
      vod_remarks: __cmsXMLField(block, "note") || __cmsXMLField(block, "state"),
      vod_actor: __cmsXMLField(block, "actor"),
      vod_director: __cmsXMLField(block, "director"),
      vod_content: __cmsXMLField(block, "des"),
      vod_time: __cmsXMLField(block, "last"),
      vod_play_from: playFrom.join("$$$"),
      vod_play_url: playURL.join("$$$")
    });
  }
  return data;
}
function __cmsFetch(query) {
  var api = __str(__config.api);
  var separator = api.indexOf("?") >= 0 ? (api.slice(-1) === "?" || api.slice(-1) === "&" ? "" : "&") : "?";
  var response = __request(api + separator + query, { headers: __config.headers || {} });
  var text = typeof response === "string" ? response : response.text;
  var status = typeof response === "string" ? 200 : response.status;
  if (!text) throw new Error("采集接口无响应（HTTP " + status + "）");
  var trimmed = __trim(text);
  if (trimmed.charAt(0) === "<") return __cmsParseXML(trimmed);
  try { return JSON.parse(trimmed); } catch (e) {
    throw new Error("采集接口返回不是 JSON/XML，请检查接口地址");
  }
}
function __cmsCategories() {
  if (__config.categories && __config.categories.length) return __config.categories;
  var data = __cmsFetch("ac=list");
  var categories = __categoriesFromClass(data["class"] || []);
  if (!categories.length) {
    data = __cmsFetch("ac=videolist&pg=1");
    categories = __categoriesFromClass(data["class"] || []);
  }
  return categories.length ? categories : [{ id: "", name: "全部" }];
}
function __cmsPage(query, fallbackQuery, page) {
  var data = __cmsFetch(query);
  if ((!data.list || !data.list.length) && page === 1 && fallbackQuery) {
    try {
      var fallback = __cmsFetch(fallbackQuery);
      if (fallback.list && fallback.list.length) data = fallback;
    } catch (e) {}
  }
  return __pageResult(data, page, __config.baseURL);
}
function __cmsCatalog(page, category) {
  var tid = category ? "&t=" + encodeURIComponent(category) : "";
  return __cmsPage(
    "ac=videolist" + tid + "&pg=" + page,
    "ac=detail" + tid + "&pg=" + page,
    page
  );
}
function __cmsSearch(page, query) {
  var wd = "&wd=" + encodeURIComponent(query);
  return __cmsPage("ac=videolist" + wd + "&pg=" + page, "ac=detail" + wd + "&pg=" + page, page);
}
function __cmsDetail(sourceId) {
  var ids = encodeURIComponent(sourceId);
  var data = null;
  try { data = __cmsFetch("ac=detail&ids=" + ids); } catch (e) { data = null; }
  var vod = data && data.list && data.list.length ? data.list[0] : null;
  if (!vod || !vod.vod_play_url) {
    // XML 站（type 0）详情走 ac=videolist&ids=，部分 JSON 站
    // ac=detail 不带播放地址时也回退到 videolist。
    try {
      var fallback = __cmsFetch("ac=videolist&ids=" + ids);
      if (fallback.list && fallback.list.length &&
          (fallback.list[0].vod_play_url || !vod)) {
        vod = fallback.list[0];
      }
    } catch (e) {}
  }
  if (!vod) throw new Error("采集接口详情为空");
  return __detailFromVod(vod, sourceId, __config.baseURL);
}

// ---- guo 模块导出 ----
var __knownCategories = null;
module.exports = {
  validCategory: function (category) {
    if (!category) return true;
    if (!__knownCategories) return true;
    return __knownCategories.some(function (item) { return item.id === category; });
  },
  categories: function () {
    var loaded = __ensureInit();
    var categories;
    if (loaded.kind === "native") return loaded.candidate.categories();
    if (loaded.kind === "cms") categories = __cmsCategories();
    else if (loaded.kind === "rule") categories = __ruleCategories(loaded.candidate);
    else categories = __spiderCategories(loaded);
    __knownCategories = categories;
    return categories;
  },
  catalogPage: function (page, category) {
    var loaded = __ensureInit();
    page = Number(page) || 1;
    if (loaded.kind === "native") return loaded.candidate.catalogPage(page, category);
    if (loaded.kind === "cms") return __cmsCatalog(page, category);
    if (loaded.kind === "rule") return __ruleCatalog(loaded.candidate, page, category);
    return __spiderCatalog(loaded, page, category);
  },
  search: function (page, query) {
    var loaded = __ensureInit();
    page = Number(page) || 1;
    if (loaded.kind === "native") {
      if (typeof loaded.candidate.search !== "function") return { items: [], hasMore: false, warning: "该源不支持搜索" };
      return loaded.candidate.search(page, query);
    }
    if (loaded.kind === "cms") return __cmsSearch(page, query);
    if (loaded.kind === "rule") return __ruleSearch(loaded.candidate, page, query);
    return __spiderSearch(loaded, page, query);
  },
  detail: function (sourceId) {
    var loaded = __ensureInit();
    if (loaded.kind === "native") return loaded.candidate.detail(sourceId);
    if (loaded.kind === "cms") return __cmsDetail(sourceId);
    if (loaded.kind === "rule") return __ruleDetail(loaded.candidate, sourceId);
    return __spiderDetail(loaded, sourceId);
  },
  resolveMedia: function (task) {
    var loaded = __ensureInit();
    if (loaded.kind === "native") return loaded.candidate.resolveMedia(task);
    var payload = __chapterPayload(task);
    if (!payload.u) throw new Error("分集缺少播放标识，请刷新详情后重试");
    function playOne(flag, playId) {
      if (loaded.kind === "cms") {
        var url = __absURL(__config.baseURL || "", playId);
        var parse = /\.(html?|php)(\?|#|$)/i.test(url) && !/\.(m3u8|mp4|flv|mkv)(\?|#|$)/i.test(url) ? 1 : 0;
        return __mediaFromPlay({ parse: parse, url: url }, playId);
      }
      if (loaded.kind === "rule") return __rulePlay(loaded.candidate, flag, playId);
      return __spiderPlay(loaded, flag, playId);
    }
    var attempts = [{ f: payload.f, u: payload.u }].concat(payload.alt || []);
    var media = null;
    var variants = [];
    var lastError = null;
    for (var i = 0; i < attempts.length; i++) {
      try {
        var resolved = playOne(attempts[i].f, attempts[i].u);
        if (!media) {
          media = resolved;
          if (!media.name) media.name = attempts[i].f;
          if (resolved.variants) variants = variants.concat(resolved.variants);
        } else {
          variants.push({ name: resolved.name || attempts[i].f, url: resolved.url, referer: resolved.referer, credentials: resolved.credentials });
        }
      } catch (e) {
        lastError = e;
        if (!media && i === attempts.length - 1) throw e;
      }
      if (media && variants.length >= 3) break;
    }
    if (!media) throw lastError || new Error("播放解析失败");
    delete media.variants;
    if (variants.length) media.variants = variants.slice(0, 3);
    return media;
  }
};
`
