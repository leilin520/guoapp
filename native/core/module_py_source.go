package core

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"unicode/utf8"
)

// TVBox/FongMi Python 源（base.spider）支持，首版。
//
// 路径选择（详见 docs/py-source.md）：不做 JS 里的 Python 子集解释
// （不现实），首版把 .py 源在安装时转换成一个普通 guo JS 模块：
// 原始 Python 代码以 base64 随模块保存，JS 层只做 TVBox dict 到
// guo 模块接口（categories/catalogPage/search/detail/resolveMedia）
// 的字段映射，真正的 Python 执行经 host.pyCall 交给宿主运行时。
//
// 宿主运行时现状：
//   - 桌面（macOS/Linux/Windows）：module_py_runtime_desktop.go 用
//     系统 Python 3 子进程真跑（常驻进程 + requests/base.spider
//     垫片，见 module_py_bootstrap.go）。
//   - iOS：module_py_runtime_ios.go 内嵌 BeeWare CPython 3.13
//     （CI 打包进 Runner.app，dlopen + dlsym 调 C API，单解释器
//     串行队列，多源靠 key 隔离 Spider 实例）。
//   - Android：module_py_runtime_android.go 内嵌 Chaquopy 预编译
//     CPython 3.11（三 ABI，CI 打包 libpython + 标准库 assets，
//     首用解压标准库到数据目录，dlopen + dlsym 调 C API，单解释
//     器串行队列，多源靠 key 隔离 Spider 实例）。
//
// host.pyCall 需要在 module_host.go 的 hostUtilities 里加一行接线
// （本文件不改既有文件，接线片段见 docs/py-source.md）；未接线时
// 生成的 JS 模块在 categories/detail 等入口抛出明确的
// 「PY 运行时未内置」错误，模块本身可正常安装、列出、卸载。

const (
	// 原始 PY 代码上限。生成的 main.js 里代码以 base64 存放（膨胀
	// 1/3），须留在 moduleEntryBytes（4MB）以内。
	pySourceMaxBytes = 5 << 19 // 2.5MB
	pySourceVersion  = "1.0.0"
)

// pyRuntimeUnavailableMessage 是无 Python 运行时时给用户看的统一
// 报错文案。生成的 JS 与移动端 stub 共用同一句式，方便识别。
const pyRuntimeUnavailableMessage = "PY 运行时未内置：此源是 TVBox Python 源，当前平台尚未接入 Python 解释器，暂时无法打开。源代码已随模块保存，接入运行时后可直接使用；桌面版可用系统 Python 3、iOS/Android 版已内嵌 CPython 运行。"

// pyRuntimeDataDir 是应用数据目录，由 newNativeEngine 注入；
// Android 内嵌运行时把标准库解压到其下的 python-runtime/。
// 桌面/iOS 不用。引擎重建（换目录）时覆盖，解释器已初始化则
// 不受影响（标准库路径在初始化时已固定）。
var pyRuntimeDataDir string

func setPyRuntimeDataDir(directory string) { pyRuntimeDataDir = directory }

var (
	// from base.spider import Spider / import base.spider 等。
	pyBaseSpiderImport = regexp.MustCompile(`(?m)^[ \t]*(?:from[ \t]+base\.spider[ \t]+import[ \t]|import[ \t]+base\.spider\b|from[ \t]+base[ \t]+import[ \t]+spider\b)`)
	// class Spider(Spider): / class Spider(BaseSpider): / class Spider:
	pySpiderClass  = regexp.MustCompile(`(?m)^class[ \t]+Spider[ \t]*(\([^)]*\))?[ \t]*:`)
	pySpiderMethod = regexp.MustCompile(`(?m)^[ \t]+def[ \t]+(homeContent|homeVideoContent|categoryContent|detailContent|searchContent|playerContent)[ \t]*\(`)
	pyGetName      = regexp.MustCompile("(?m)^[ \\t]*def[ \\t]+getName[ \\t]*\\([^)]*\\)[ \\t]*:[ \\t]*(?:\\r?\\n[ \\t]*)?return[ \\t]+(?:u|U)?('(?:\\\\.|[^'\\\\])*'|\"(?:\\\\.|[^\"\\\\])*\")")
	pyNameAssign   = regexp.MustCompile("(?m)^[ \\t]+(?:self\\.)?name[ \\t]*=[ \\t]*(?:u|U)?('(?:\\\\.|[^'\\\\])*'|\"(?:\\\\.|[^\"\\\\])*\")")
	pyURLHost      = regexp.MustCompile(`https?://([A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?)`)
)

// convertPythonSource 识别 TVBox Python 源并转换成 guo JS 模块的
// manifest.json 与 main.js 内容，供 module_install.go 的安装入口
// 在 zip/JS/CMS 等既有路径之前（或之后、其失败时）调用：
//
//	manifest, code, ok, err := convertPythonSource(raw)
//	if ok && err != nil { return err }        // 是 PY 源但有问题
//	if ok { /* 用 manifest/code 走 parseModule + writeModuleLocked */ }
//	// ok == false：不是 PY 源，继续原有路径
//
// ok=false 表示 raw 不是 TVBox Python 源（JS/JSON/zip/普通文本），
// 调用方应继续原有处理；ok=true 且 err!=nil 表示确认为 PY 源但
// 无法转换（如超过大小上限、import 了 base.spider 却没有 Spider
// 类），应把 err 直接报给用户，不要再当作其它格式重试。
func convertPythonSource(raw []byte) (manifest, code []byte, ok bool, err error) {
	return convertPythonSourceExt(raw, "")
}

// convertPythonSourceExt 同 convertPythonSource，另把 TVBox 的
// ext/extend 参数（订阅配置里给源的初始化参数）一并嵌入模块，
// 运行时传给 Spider.init(extend)。无 ext 时传空串。
func convertPythonSourceExt(raw []byte, extend string) (manifest, code []byte, ok bool, err error) {
	return convertPythonSourceNamedExt(raw, extend, "")
}

// convertPythonSourceNamedExt 同 convertPythonSourceExt，name 非空
// 时覆盖从源码提取的名称（订阅站点名/手动添加名优先）。
func convertPythonSourceNamedExt(raw []byte, extend, name string) (manifest, code []byte, ok bool, err error) {
	return convertPythonSourceNamedExtSearch(raw, extend, name, -1)
}

// convertPythonSourceNamedExtSearch 同 convertPythonSourceNamedExt，
// searchable 是 TVBox 站点的 searchable 字段（0 时不声明搜索能力，
// 其余保持默认声明）。
func convertPythonSourceNamedExtSearch(raw []byte, extend, name string, searchable int) (manifest, code []byte, ok bool, err error) {
	return convertPythonSourceNamedExtSearchFrom(raw, extend, name, searchable, "")
}

// convertPythonSourceNamedExtSearchFrom 同上，convertedFrom 非空
// （tvbox 配置导入）时写进 manifest 供 TVBOX 分类；为空保持
// 原 "tvbox-python" 标记。
func convertPythonSourceNamedExtSearchFrom(raw []byte, extend, name string, searchable int, convertedFrom string) (manifest, code []byte, ok bool, err error) {
	source, isPY, detectErr := detectPythonSource(raw)
	if !isPY {
		return nil, nil, false, nil
	}
	if detectErr != nil {
		return nil, nil, true, detectErr
	}
	if len(source) > pySourceMaxBytes {
		return nil, nil, true, fmt.Errorf("Python 源超过 %d KB，无法转换", pySourceMaxBytes>>10)
	}

	sum := sha256.Sum256(source)
	digest := hex.EncodeToString(sum[:])
	id := "py" + digest[:12]
	if extend != "" || cleanSourceName(name) != "" {
		// 同一 PY 文件配不同 ext/站点名是不同站点，ID 须区分；
		// 无 ext 无覆盖名时保持旧 ID，不影响已装模块。
		variant := sha256.Sum256([]byte(digest + "\x00" + extend + "\x00" + cleanSourceName(name)))
		id = "py" + hex.EncodeToString(variant[:])[:12]
	}
	if cleanSourceName(name) == "" {
		name = pythonSourceName(source, digest)
	} else {
		name = cleanSourceName(name)
	}

	hosts := pythonSourceHosts(source)
	adult := false
	capabilities := []string{"search"}
	if searchable == 0 {
		capabilities = []string{}
	}
	manifestValue := ModuleManifest{
		ID:                id,
		Name:              name,
		Version:           pySourceVersion,
		Description:       "TVBox Python 源 · 桌面版用系统 Python 3、iOS 版内嵌 CPython 运行，Android 暂未内置 PY 运行时",
		Runtime:           moduleRuntimeJS,
		API:               1,
		Hosts:             hosts,
		Capabilities:      capabilities,
		Adult:             &adult,
		AllowEmptyCatalog: true,
		ConvertedFrom:     convertedFrom,
	}
	if manifestValue.ConvertedFrom == "" {
		manifestValue.ConvertedFrom = "tvbox-python"
	}
	manifestJSON, marshalErr := json.MarshalIndent(struct {
		ModuleManifest
		PYSHA256 string `json:"pySha256"`
	}{manifestValue, digest}, "", "  ")
	if marshalErr != nil {
		return nil, nil, true, marshalErr
	}

	code = []byte(pythonModuleJS(name, source, extend))
	if len(code) > moduleEntryBytes {
		return nil, nil, true, fmt.Errorf("Python 源转换后超过 %d MB，无法安装", moduleEntryBytes>>20)
	}
	// 生成物必须能被现有模块管线接受；这里提前验一遍，失败说明
	// 转换器自身有 bug，按 PY 源错误上报而不是装一个坏模块。
	if _, parseErr := parseModule(manifestJSON, code); parseErr != nil {
		return nil, nil, true, fmt.Errorf("Python 源转换失败：%w", parseErr)
	}
	return manifestJSON, code, true, nil
}

// detectPythonSource 判断 raw 是否 TVBox Python 源。返回的 source
// 已去掉 UTF-8 BOM 并统一换行；非 UTF-8（如 GBK 声明的源）原样
// 保留字节，交给 Python 侧按 coding 声明/GBK 解码。
func detectPythonSource(raw []byte) (source []byte, isPY bool, err error) {
	trimmed := raw
	trimmed = trimBOM(trimmed)
	if len(trimmed) == 0 || isBinaryContent(trimmed) {
		return nil, false, nil
	}
	text := string(trimmed)
	// JSON（CMS/订阅配置）与 JS 模块先排除，避免误判。
	head := strings.TrimSpace(text)
	if strings.HasPrefix(head, "{") || strings.HasPrefix(head, "[") {
		return nil, false, nil
	}
	hasImport := pyBaseSpiderImport.MatchString(text)
	hasClass := pySpiderClass.MatchString(text)
	hasMethod := pySpiderMethod.MatchString(text)
	switch {
	case hasClass && hasMethod:
		// 标准形态：class Spider(...) 且实现了 TVBox 方法。
		// 有些源不 import base.spider（自带兜底基类），同样接受。
	case hasImport && hasClass:
		// import 了 base.spider 且有 Spider 类，但方法名不在
		// 已知集合里（极少数改名/动态定义）：仍按 PY 源处理，
		// 运行时报错会比安装时误拒更清楚。
	case hasImport:
		return nil, true, errors.New("Python 源 import 了 base.spider，但没有找到 class Spider，无法转换")
	default:
		return nil, false, nil
	}
	normalized := strings.ReplaceAll(text, "\r\n", "\n")
	return []byte(normalized), true, nil
}

func trimBOM(raw []byte) []byte {
	return []byte(strings.TrimPrefix(string(raw), "\ufeff"))
}

func isBinaryContent(raw []byte) bool {
	limit := min(len(raw), 4096)
	for _, b := range raw[:limit] {
		if b == 0 {
			return true
		}
	}
	return false
}

// pythonSourceName 提取源名称：优先 getName() 的字面量返回，其次
// name 赋值，都没有则用摘要生成稳定占位名。只做静态提取，不执行
// 代码（安装预览阶段不能跑源代码）。
var pyGetNameVar = regexp.MustCompile(`(?m)^[ \t]*def[ \t]+getName[ \t]*\([^)]*\)[ \t]*:[ \t]*(?:\r?\n[ \t]*)?return[ \t]+([A-Za-z_][A-Za-z0-9_]*)[ \t]*$`)

func pythonSourceName(source []byte, digest string) string {
	text := string(source)
	// getName 返回模块级常量（如 return SRC_NAME）时解析该常量赋值。
	if match := pyGetNameVar.FindStringSubmatch(text); match != nil {
		assign := regexp.MustCompile(`(?m)^` + regexp.QuoteMeta(match[1]) + `[ \t]*=[ \t]*(?:u|U)?('(?:\\.|[^'\\])*'|"(?:\\.|[^"\\])*")`)
		if value := assign.FindStringSubmatch(text); value != nil {
			if name := cleanPythonName(unquotePythonString(value[1])); name != "" && !isGenericSourceName(name) {
				return name
			}
		}
	}
	for _, pattern := range []*regexp.Regexp{pyGetName, pyNameAssign} {
		if match := pattern.FindStringSubmatch(text); match != nil {
			if name := cleanPythonName(unquotePythonString(match[1])); name != "" {
				return name
			}
		}
	}
	if name := pythonCommentName(text); name != "" {
		return name
	}
	return "本地 PY 源"
}

// pythonCommentName 取文件头注释首行作源名（对齐插件版文件名/
// 注释取名，不生成 hash 占位名）。
func pythonCommentName(text string) string {
	lines := strings.Split(text, "\n")
	if len(lines) > 30 {
		lines = lines[:30]
	}
	for _, line := range lines {
		line = strings.TrimSpace(line)
		if !strings.HasPrefix(line, "#") {
			continue
		}
		name := cleanPythonName(strings.TrimSpace(strings.TrimLeft(line, "# ")))
		lower := strings.ToLower(name)
		if name == "" || strings.Contains(lower, "coding") || strings.Contains(lower, "http") || strings.Contains(name, "作者") || strings.Contains(name, "版本") {
			continue
		}
		for _, sep := range []string{"——", "—", " - ", "：", ":", "|"} {
			if i := strings.Index(name, sep); i > 0 {
				name = strings.TrimSpace(name[:i])
				break
			}
		}
		if len([]rune(name)) >= 2 && len([]rune(name)) <= 24 && !isGenericSourceName(name) {
			return name
		}
	}
	return ""
}

func cleanPythonName(name string) string {
	name = strings.TrimSpace(name)
	name = strings.Map(func(r rune) rune {
		if r < 0x20 || r == 0x7f {
			return -1
		}
		return r
	}, name)
	if runes := []rune(name); len(runes) > 40 {
		name = string(runes[:40])
	}
	return strings.TrimSpace(name)
}

// unquotePythonString 还原 Python 字符串字面量（单/双引号）的
// 常见转义，足够提取 getName 的显示名。
func unquotePythonString(literal string) string {
	if len(literal) < 2 {
		return ""
	}
	body := literal[1 : len(literal)-1]
	if !strings.Contains(body, `\`) {
		return body
	}
	var out strings.Builder
	for i := 0; i < len(body); i++ {
		if body[i] != '\\' || i+1 >= len(body) {
			out.WriteByte(body[i])
			continue
		}
		i++
		switch body[i] {
		case 'n':
			out.WriteByte('\n')
		case 't':
			out.WriteByte('\t')
		case 'r':
			out.WriteByte('\r')
		case 'u':
			if i+4 < len(body) {
				if value, err := strconv.ParseInt(body[i+1:i+5], 16, 32); err == nil {
					out.WriteRune(rune(value))
					i += 4
					continue
				}
			}
			out.WriteByte('u')
		case 'x':
			if i+2 < len(body) {
				if value, err := strconv.ParseInt(body[i+1:i+3], 16, 32); err == nil {
					out.WriteByte(byte(value))
					i += 2
					continue
				}
			}
			out.WriteByte('x')
		default:
			out.WriteByte(body[i])
		}
	}
	return out.String()
}

// pythonSourceHosts 静态提取代码里出现的 http(s) 主机名写入
// manifest.hosts：既是给用户看的访问范围声明，也让将来 JS 层
// 需要 host.fetch 时有白名单。注意 PY 代码在子进程里用 urllib
// 直连，不受这份名单约束（见 docs 的安全说明）。
func pythonSourceHosts(source []byte) []string {
	seen := map[string]bool{}
	var hosts []string
	for _, match := range pyURLHost.FindAllSubmatch(source, -1) {
		host := strings.ToLower(string(match[1]))
		if seen[host] || !strings.Contains(host, ".") {
			continue
		}
		if host == "127.0.0.1" || host == "localhost" ||
			strings.HasSuffix(host, ".invalid") ||
			strings.HasSuffix(host, ".example.com") || host == "example.com" ||
			strings.Contains(host, "..") {
			continue
		}
		seen[host] = true
		hosts = append(hosts, host)
		if len(hosts) >= 32 {
			break
		}
	}
	sort.Strings(hosts)
	if hosts == nil {
		hosts = []string{}
	}
	return hosts
}

// pyCallRequest 是 JS 层经 host.pyCall 传给宿主的请求（JSON）。
// Code 是原始 Python 代码的 base64；宿主按 moduleID+代码摘要
// 复用常驻解释器进程，代码不变时重复发送只是多一次解码校验。
type pyCallRequest struct {
	Code   string            `json:"code"`
	Extend string            `json:"extend"`
	Method string            `json:"method"`
	Args   []json.RawMessage `json:"args"`
}

var pyCallMethods = map[string]bool{
	"homeContent":      true,
	"homeVideoContent": true,
	"categoryContent":  true,
	"detailContent":    true,
	"searchContent":    true,
	"playerContent":    true,
	// localProxy 由本机代理服务转调（module_py_localproxy.go），
	// 不经生成的 JS。
	"localProxy": true,
}

// pyFriendlyError 把 Python traceback 收成一行可读错误，保留
// 最后一行异常信息；缺三方库时给出明确提示。
func pyFriendlyError(method, traceback string) string {
	lines := strings.Split(strings.TrimSpace(traceback), "\n")
	last := ""
	for i := len(lines) - 1; i >= 0; i-- {
		if strings.TrimSpace(lines[i]) != "" {
			last = strings.TrimSpace(lines[i])
			break
		}
	}
	if strings.Contains(last, "ModuleNotFoundError") || strings.Contains(last, "ImportError") {
		return fmt.Sprintf("PY 源缺少 Python 三方库（%s）：%s。桌面版可先用 pip 安装该库，iOS/Android 版请换一个不依赖它的源", method, last)
	}
	if last == "" {
		last = "未知错误"
	}
	return fmt.Sprintf("PY 源执行失败（%s）：%s", method, last)
}

// pyRuntimeKey 标识一个常驻 Spider 实例：模块 + 代码摘要 +
// extend 摘要。代码或 extend 变了就换新实例（重新 exec/init），
// 不变则复用、保留 init 状态。桌面子进程与 iOS 内嵌共用。
func pyRuntimeKey(moduleID string, code []byte, extend string) string {
	codeSum := sha256.Sum256(code)
	extendSum := sha256.Sum256([]byte(extend))
	return moduleID + "|" + hex.EncodeToString(codeSum[:8]) +
		"|" + hex.EncodeToString(extendSum[:4])
}

// pyHostCall 是 host.pyCall 的宿主实现，供 module_host.go 接线：
//
//	"pyCall": func(request string) (string, error) {
//		return pyHostCall(instance.ctx, p.module.manifest.ID, request)
//	},
//
// 入参 request 为 pyCallRequest 的 JSON；返回 TVBox 方法原始
// 返回值的 JSON 字符串（字段映射在生成的 JS 里做）。无运行时
// 的平台返回「PY 运行时未内置」错误。
func pyHostCall(ctx context.Context, moduleID, requestJSON string) (string, error) {
	var request pyCallRequest
	if err := json.Unmarshal([]byte(requestJSON), &request); err != nil {
		return "", errors.New("PY 调用请求无效")
	}
	if !pyCallMethods[request.Method] {
		return "", fmt.Errorf("PY 调用方法 %q 不支持", request.Method)
	}
	code, err := base64.StdEncoding.DecodeString(request.Code)
	if err != nil || len(code) == 0 || len(code) > pySourceMaxBytes {
		return "", errors.New("PY 源代码无效或过大")
	}
	if request.Args == nil {
		request.Args = []json.RawMessage{}
	}
	result, err := pyRuntimeCall(ctx, moduleID, code, request)
	if err != nil {
		return "", err
	}
	if len(result) == 0 {
		result = json.RawMessage("null")
	}
	if request.Method == "playerContent" {
		// localProxy 形态的播放地址（127.0.0.1:9978/proxy?do=py
		// 等）改写到本机代理服务，播放器请求时转调源的
		// localProxy 解密/改写（module_py_localproxy.go）。
		result = rewritePyLocalProxyPlayerResult(moduleID, code, request.Extend, result)
	}
	if request.Method != "localProxy" {
		// 封面同理：vod_pic 等字段给 localProxy 地址的源
		// （封面加密/需登录态，靠源 localProxy 解密出图），
		// 改写到本机代理，封面下载请求时转调源解密。
		result = rewritePyLocalProxyCovers(moduleID, code, request.Extend, result)
	}
	return string(result), nil
}

// pythonModuleJS 生成模块 main.js：内嵌原始 PY 代码（base64），
// JS 只做 TVBox dict -> guo 接口的映射；host.pyCall 不存在（未
// 接线或旧版本）时所有入口抛「PY 运行时未内置」。
func pythonModuleJS(name string, source []byte, extend string) string {
	nameJSON, _ := json.Marshal(name)
	extendJSON, _ := json.Marshal(extend)
	unavailableJSON, _ := json.Marshal(pyRuntimeUnavailableMessage)
	encoded := base64.StdEncoding.EncodeToString(source)
	var chunks strings.Builder
	for len(encoded) > 0 {
		part := encoded[:min(len(encoded), 120)]
		encoded = encoded[len(part):]
		chunks.WriteString(strconv.Quote(part))
		if len(encoded) > 0 {
			chunks.WriteString(" +\n  ")
		}
	}
	js := strings.NewReplacer(
		"__PY_NAME__", string(nameJSON),
		"__PY_EXTEND__", string(extendJSON),
		"__PY_UNAVAILABLE__", string(unavailableJSON),
		"__PY_CODE_B64__", chunks.String(),
	).Replace(pyModuleJSTemplate)
	if !utf8.ValidString(js) {
		// name/extend 均经 json.Marshal 转义，正常不会走到这里。
		js = strings.ToValidUTF8(js, "")
	}
	return js
}

const pyModuleJSTemplate = `// 由 TVBox Python 源自动转换（映果 PY 源支持首版）。
// 原始 Python 代码以 base64 保存在 PY_CODE_B64 中，执行经
// host.pyCall 交给宿主 Python 运行时；本文件只做 TVBox dict
// 到 guo 模块接口的字段映射。无运行时时入口抛明确错误。
const PY_NAME = __PY_NAME__;
const PY_EXTEND = __PY_EXTEND__;
const PY_UNAVAILABLE = __PY_UNAVAILABLE__;
const PY_CODE_B64 =
  __PY_CODE_B64__;

let homeCache = null;

function pyCall(method, args) {
  if (typeof host.pyCall !== "function") {
    throw new Error(PY_UNAVAILABLE);
  }
  let raw;
  try {
    raw = host.pyCall(JSON.stringify({
      code: PY_CODE_B64, extend: PY_EXTEND, method: method, args: args,
    }));
  } catch (e) {
    throw new Error(e && e.message ? e.message : String(e));
  }
  const result = JSON.parse(raw);
  return result && typeof result === "object" ? result : {};
}

function text(value) {
  return value === null || value === undefined ? "" : String(value).trim();
}

function dramaOf(item) {
  const sourceId = text(item.vod_id);
  const title = text(item.vod_name) || PY_NAME;
  const cover = text(item.vod_pic);
  const remark = text(item.vod_remarks);
  return {
    id: host.dramaId(sourceId),
    source: host.source,
    sourceId: sourceId,
    title: title,
    name: title,
    desc: remark,
    intro: text(item.vod_content) || remark,
    cover: cover,
    coverUrl: cover,
    pic: cover,
    remark: remark,
    categoryName: text(item.type_name),
    typeName: text(item.type_name),
  };
}

function pageOf(result, page) {
  const list = Array.isArray(result.list) ? result.list : [];
  const items = list.filter((item) => item && text(item.vod_id) !== "")
    .map(dramaOf);
  const pageCount = parseInt(result.pagecount, 10);
  // 无 pagecount 时按单页处理，避免把同一页重复加载。
  const hasMore = pageCount > 0 ? page < pageCount : false;
  return { items: items, hasMore: hasMore };
}

function homeResult() {
  if (homeCache) return homeCache;
  homeCache = pyCall("homeContent", [false]);
  return homeCache;
}

function chapterKey(flag, episodeId) {
  const raw = JSON.stringify([flag, episodeId]);
  return host.base64Encode(host.utf8Encode(raw))
    .replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

function decodeChapterKey(key) {
  let b64 = key.replace(/-/g, "+").replace(/_/g, "/");
  while (b64.length % 4) b64 += "=";
  return JSON.parse(host.utf8Decode(host.base64Decode(b64)));
}

module.exports = {
  // 分类在运行时才知道，静态无法校验；一律放行，真正的错误
  // 由 categories/catalogPage 抛出。
  validCategory() {
    return true;
  },

  categories() {
    const home = homeResult();
    const classes = Array.isArray(home.class) ? home.class : [];
    const categories = classes
      .filter((item) => item && text(item.type_name) !== "")
      // type_id 常含 "|" "/"（如 "tx|movie"），guo 分类 id 不允许，
      // 编码后透传，catalogPage 再解码回原值给源。
      .map((item) => ({
        id: encodeURIComponent(text(item.type_id)),
        name: text(item.type_name),
      }));
    if (categories.length === 0) {
      // 无分类的源：给一个首页入口，catalogPage 走 home 列表。
      return [{ id: "__home__", name: "首页" }];
    }
    return categories;
  },

  catalogPage(page, category) {
    if (!category || category === "__home__") {
      if (page > 1) return { items: [], hasMore: false };
      const home = homeResult();
      if (Array.isArray(home.list) && home.list.length > 0) {
        return pageOf(home, 1);
      }
      return pageOf(pyCall("homeVideoContent", []), 1);
    }
    // filters 首版不透传（guo 分类接口无筛选参数），extend 传空。
    let tid = category;
    try { tid = decodeURIComponent(category); } catch (e) { /* 原样透传 */ }
    return pageOf(
      pyCall("categoryContent", [tid, String(page), false, {}]), page);
  },

  search(page, query) {
    if (!text(query)) return { items: [], hasMore: false };
    return pageOf(pyCall("searchContent", [query, false, String(page)]), page);
  },

  detail(sourceId) {
    const result = pyCall("detailContent", [[sourceId]]);
    const list = Array.isArray(result.list) ? result.list : [];
    if (list.length === 0) {
      throw new Error(PY_NAME + " 未返回详情");
    }
    const item = list[0];
    const drama = dramaOf(item);
    if (!drama.sourceId) drama.sourceId = sourceId;
    drama.id = host.dramaId(drama.sourceId);
    const introParts = [text(item.vod_content), text(item.vod_actor),
      text(item.vod_director), text(item.vod_year), text(item.vod_area)]
      .filter((part) => part !== "");
    if (introParts.length > 0) drama.intro = introParts.join(" · ");
    drama.desc = drama.intro;

    const flags = text(item.vod_play_from).split("$$$");
    const rawLines = text(item.vod_play_url).split("$$$");
    const playLines = [];
    rawLines.forEach((line, lineIndex) => {
      const flag = text(flags[lineIndex]) || ("线路" + (lineIndex + 1));
      const chapters = [];
      line.split("#").forEach((episode) => {
        const cut = episode.lastIndexOf("$");
        if (cut < 0) return;
        const title = text(episode.slice(0, cut)) || ("第" + (chapters.length + 1) + "集");
        const episodeId = episode.slice(cut + 1).trim();
        if (!episodeId) return;
        chapters.push({
          id: host.chapterId(drama.sourceId, chapterKey(flag, episodeId)),
          source: host.source,
          title: title,
          currentEpisode: chapters.length + 1,
          pageUrl: /^https?:\/\//.test(episodeId) ? episodeId : "",
        });
      });
      if (chapters.length > 0) playLines.push({ name: flag, chapters: chapters });
    });
    const detail = {
      drama: drama,
      chapters: playLines.length > 0 ? playLines[0].chapters : [],
    };
    if (playLines.length > 1) detail.lines = playLines;
    return detail;
  },

  resolveMedia(task) {
    const chapterId = task && task.chapter ? text(task.chapter.id) : "";
    const key = chapterId.slice(chapterId.lastIndexOf(":") + 1);
    let flag = "";
    let episodeId = "";
    try {
      const decoded = decodeChapterKey(key);
      flag = text(decoded[0]);
      episodeId = text(decoded[1]);
    } catch (e) {
      throw new Error(PY_NAME + " 剧集标识无效，请重新打开详情");
    }
    const result = pyCall("playerContent", [flag, episodeId, []]);
    let url = result.url;
    const variants = [];
    if (Array.isArray(url)) {
      // TVBox 形态：[名称, 地址, 名称, 地址...] 或 [地址...]
      const urls = [];
      url.forEach((entry, index) => {
        if (/^https?:\/\//i.test(text(entry))) {
          const label = index > 0 && !/^https?:\/\//i.test(text(url[index - 1]))
            ? text(url[index - 1]) : "";
          urls.push({ name: label, url: text(entry) });
        }
      });
      url = urls.length > 0 ? urls[0].url : "";
      urls.slice(1, 4).forEach((item) => variants.push(item));
    }
    url = text(url);
    const direct = /\.(m3u8|mp4|mkv|flv|ts|mov)(\?|#|$)/i.test(url);
    if (!url || ((result.parse === 1 || result.jx === 1) && !direct)) {
      throw new Error(PY_NAME + " 返回的是解析页（parse=1），当前不支持 WebView 解析");
    }
    const header = result.header && typeof result.header === "object"
      ? result.header : {};
    const pick = (names) => {
      for (const name of names) {
        for (const key of Object.keys(header)) {
          if (key.toLowerCase() === name && text(header[key])) {
            return text(header[key]);
          }
        }
      }
      return "";
    };
    const referer = pick(["referer", "referrer"]);
    return {
      name: flag,
      url: url,
      variants: variants,
      referer: referer,
      credentials: {
        referer: referer,
        userAgent: pick(["user-agent"]),
        cookie: pick(["cookie"]),
        origin: pick(["origin"]),
      },
    };
  },
};
`
