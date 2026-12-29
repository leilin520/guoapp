package core

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"runtime"
	"strings"
	"sync"
	"time"
)

// TVBox JAR 爬虫（csp_ 类）支持，仅 Android。
//
// 路径与 PY 源一致：站点在安装时转换成普通 guo JS 模块，JS 层
// 只做 TVBox dict -> guo 接口的字段映射，真正的爬虫执行经
// host.jarCall 交给宿主。宿主实现分平台：
//   - Android：module_jar_runtime_android.go 经 JNI 回调 Kotlin
//     JarSpiderBridge，DexClassLoader 加载配置给的 spider jar，
//     反射调用 com.github.catvod.spider.<类名> 的 TVBox Spider
//     方法（homeContent/categoryContent/detailContent/
//     searchContent/playerContent 等），jar 下载/缓存/md5 校验
//     也在 Kotlin 侧（filesDir/jar-spiders）。
//   - 其他平台：module_jar_runtime_stub.go 直接报「仅安卓版
//     支持」；tvbox 导入时非安卓也逐项标注跳过，不安装。
//     安卓装好的 JAR 模块经备份迁到 iOS/Mac 时打开会得到这句
//     明确报错，模块本身可列出/卸载。
//
// 安全边界：jar 是任意代码执行，与 PY/JS 源同级——只装用户
// 自己导入的配置，确认页照常列出站点；jar 地址只收公网
// http(s)，本地/内网地址在转换阶段拒绝。

const jarSourceVersion = "1.1.1"

// jarErrorPrefix 是 Kotlin handler 返回错误时的哨兵前缀，须与
// JarSpiderBridge.kt 的 ERROR_PREFIX 一致。
const jarErrorPrefix = "\x01JAR_ERROR\x01"

const jarUnavailableMessage = "JAR 爬虫仅安卓版支持：此源是 TVBox spider jar（csp_ 类），当前平台没有 Java/ART 运行时，无法打开。请在安卓版使用，或换一个 CMS/JS/PY 源。"

// jarRuntimeSupported 报告当前平台能否运行 JAR 爬虫。变量形态
// 方便测试覆盖（导入分类在非安卓 CI 上也要能测安卓分支）。
var jarRuntimeSupported = runtime.GOOS == "android"

// jarCallRequest 是 JS 层经 host.jarCall 传给宿主的请求（JSON）。
// Jar 是 spider jar 下载地址，MD5 是配置声明的校验值（可空），
// ClassName 是 csp_ 后面的类名（或完整类名），Extend 是站点
// ext 参数（传给 Spider.init），Args 与 PY 源同形。
type jarCallRequest struct {
	Jar       string            `json:"jar"`
	MD5       string            `json:"md5,omitempty"`
	ClassName string            `json:"className"`
	Extend    string            `json:"extend"`
	// SiteKey 是配置站点 key，宿主在 init 前写入 Spider.siteKey
	// （FongMi/TVBox 同做法；Amns 等爬虫靠它查站点配置，
	// 缺失时 detailContent 可能数组越界 length=2; index=2）。
	SiteKey string `json:"siteKey,omitempty"`
	Method    string            `json:"method"`
	Args      []json.RawMessage `json:"args"`
	// ModuleID 由 Go 宿主填入（JS 不传），Kotlin 侧按它缓存
	// Spider 实例，保留 init 状态。
	ModuleID string `json:"moduleId,omitempty"`
	// Fresh 由 JS 在用户强制刷新时传 true：跳过 Go 结果缓存
	// 读取（仍回写缓存，并失效该模块的分类缓存）。
	Fresh bool `json:"fresh,omitempty"`
}

var jarCallMethods = map[string]bool{
	"homeContent":      true,
	"homeVideoContent": true,
	"categoryContent":  true,
	"detailContent":    true,
	"searchContent":    true,
	"playerContent":    true,
	// sniff 是宿主伪方法：parse=1 解析页 WebView 嗅探直链
	// （安卓 Kotlin 侧隐藏 WebView 拦截 m3u8/mp4/flv/mpd）。
	"sniff": true,
}

// jarCallTimeout 与 PY 运行时一致：爬虫网络请求再慢也该在
// 一分钟内返回，超时先报错。Kotlin 侧 invoke 超时（52 秒，
// 见 JarSpiderBridge.INVOKE_TIMEOUT_MS）先于此处触发并隔离
// 毒化实例，下一次调用重建实例，不再被挂死的爬虫拖住。
const jarCallTimeout = 55 * time.Second

// jarMaxResultBytes 是单次 JAR 结果上限：home/category/detail
// 的 JSON 正常远小于此；超限多半是爬虫异常输出，拒绝可避免
// JNI/HTTP 拷贝 + json.Valid + JS 解析的内存尖峰闪退。
// Kotlin 侧同有 8M 字符上限（MAX_RESULT_CHARS）。结果要在
// Kotlin/HTTP/Go/JS 间多份拷贝，16MB 的尖峰在低端机足以
// 触发 OOM/LMK 闪退，8MB 对 home/detail JSON 仍很宽裕。
const jarMaxResultBytes = 8 << 20

// parseSpiderJarField 解析 TVBox 配置的 spider 字段与站点 jar
// 字段：形态为「地址」或「地址;md5;校验值」。地址相对配置
// 地址补全、中文域名转 punycode；只收公网 http(s)，本地/
// 内网/非 http 返回空地址（调用方据此标注跳过原因）。
func parseSpiderJarField(value, origin string) (address, md5sum string) {
	parts := strings.Split(strings.TrimSpace(value), ";")
	if len(parts) == 0 {
		return "", ""
	}
	address = resolveSiteAddress(origin, strings.TrimSpace(parts[0]))
	if !isHTTPOrigin(address) || isLocalOrPrivateAddress(address) {
		return "", ""
	}
	address = punycodeAddress(address)
	for i := 1; i+1 < len(parts); i++ {
		if strings.EqualFold(strings.TrimSpace(parts[i]), "md5") {
			candidate := strings.ToLower(strings.TrimSpace(parts[i+1]))
			if len(candidate) == 32 && isHexString(candidate) {
				md5sum = candidate
			}
		}
	}
	return address, md5sum
}

func isHexString(value string) bool {
	for _, char := range value {
		if !(char >= '0' && char <= '9' || char >= 'a' && char <= 'f') {
			return false
		}
	}
	return value != ""
}

// jarClassName 从站点 api 提取爬虫类名：csp_Foo -> Foo；
// 裸类名（type 3 的 api 不是地址）原样；完整类名含点也原样
// （Kotlin 侧先按完整名找，找不到再拼 catvod 包名）。
func jarClassName(api string) string {
	api = strings.TrimSpace(api)
	if strings.HasPrefix(api, "csp_") {
		return strings.TrimSpace(strings.TrimPrefix(api, "csp_"))
	}
	if strings.Contains(api, "://") || strings.Contains(api, "/") {
		return ""
	}
	return api
}

// convertJarSite 把一个 JAR 站点转换成 guo JS 模块的 manifest
// 与 main.js。jarAddress 已由 parseSpiderJarField 校验。
func convertJarSite(name, className, jarAddress, jarMD5, extend, siteKey string, searchable, filterable int) (manifest, code []byte, err error) {
	name = cleanSourceName(name)
	if name == "" {
		name = className
	}
	if className == "" || jarAddress == "" {
		return nil, nil, errors.New("JAR 站点缺少爬虫类名或 spider jar 地址")
	}
	seed := jarAddress + "\x00" + className + "\x00" + extend + "\x00" + siteKey + "\x00" + name
	sum := sha256.Sum256([]byte(seed))
	id := "jar" + hex.EncodeToString(sum[:])[:12]
	hosts := []string{}
	if parsed, parseErr := url.Parse(jarAddress); parseErr == nil && parsed.Hostname() != "" {
		hosts = append(hosts, strings.ToLower(parsed.Hostname()))
	}
	adult := looksAdultName(name)
	capabilities := []string{"search"}
	if searchable == 0 {
		capabilities = []string{}
	}
	manifestValue := ModuleManifest{
		ID:                id,
		Name:              name,
		Version:           jarSourceVersion,
		Description:       "TVBox JAR 爬虫（csp_" + className + "）· 仅安卓版运行（DexClassLoader 加载 spider jar），iOS/Mac 无法运行",
		Runtime:           moduleRuntimeJS,
		API:               1,
		Hosts:             hosts,
		Capabilities:      capabilities,
		Adult:             &adult,
		AllowEmptyCatalog: true,
		ConvertedFrom:     "tvbox",
	}
	manifestJSON, marshalErr := json.MarshalIndent(struct {
		ModuleManifest
		JarClass string `json:"jarClass"`
		JarURL   string `json:"jarUrl"`
	}{manifestValue, className, jarAddress}, "", "  ")
	if marshalErr != nil {
		return nil, nil, marshalErr
	}
	code = []byte(jarModuleJS(name, className, jarAddress, jarMD5, extend, siteKey, filterable != 0))
	if len(code) > moduleEntryBytes {
		return nil, nil, fmt.Errorf("JAR 源转换后超过 %d MB，无法安装", moduleEntryBytes>>20)
	}
	if _, parseErr := parseModule(manifestJSON, code); parseErr != nil {
		return nil, nil, fmt.Errorf("JAR 源转换失败：%w", parseErr)
	}
	return manifestJSON, code, nil
}

// JAR 宿主本地 HTTP 兜底通道端点：安卓 Kotlin 侧在
// 127.0.0.1 随机端口起服务，Dart 初始化时把端口/令牌经
// jarHost 动作交给这里。真机出现过 JNI 注册与 Go 侧状态
// 不共享（loadLibrary 与 Dart FFI dlopen 两份 .so），报
// 「宿主未注册」；HTTP 通道与 .so 份数无关，作为主通道，
// JNI 保留为无端点时的兜底（见 module_jar_runtime_android.go）。
var jarHostEndpoint struct {
	sync.Mutex
	url   string
	token string
}

// setJarHostEndpoint 记录 Dart 转交的本地端点；只收回环地址。
func setJarHostEndpoint(address, token string) error {
	parsed, err := url.Parse(address)
	if err != nil || parsed.Scheme != "http" ||
		(parsed.Hostname() != "127.0.0.1" && parsed.Hostname() != "localhost") ||
		parsed.Port() == "" || token == "" {
		return errors.New("JAR 宿主端点无效")
	}
	jarHostEndpoint.Lock()
	jarHostEndpoint.url = strings.TrimRight(address, "/")
	jarHostEndpoint.token = token
	jarHostEndpoint.Unlock()
	return nil
}

var errJarHostNoEndpoint = errors.New("JAR 宿主端点未设置")

// jarInFlight 限制同时执行的 JAR 调用数（见 jarHostCall）。
// 宿主侧同实例方法本就串行，4 路足够多源并行；超时未归还
// 的槽位如实占用，防堆积。
// 4 路：低端机 8 路爬虫并行解析大 JSON 易把 PSS 顶到被
// LMK 杀（闪退）；与 Kotlin invokePool 核心线程数对齐。
var jarInFlight = make(chan struct{}, 4)

// errJarHostConnect 标记「爬虫尚未执行」的失败：拨号被拒、
// 或宿主执行前拒绝（非 200，如 403 令牌/请求体过大）。
// 只有这类失败可回落 JNI；超时/断连时宿主可能已执行
// 许久，回落会把同一爬虫方法再跑一遍（见 runtime_android）。
var errJarHostConnect = errors.New("JAR 宿主本地通道连接失败")

// jarHTTPClient 是回环通道的共享客户端：Transport 复用
// keep-alive 连接（Kotlin serve 侧同连接连读多请求），
// 不再每次调用新建 Transport + TCP 连接。回环不走代理；
// 端点端口变化时旧连接按 IdleConnTimeout 自行回收。
var jarHTTPClient = &http.Client{
	Timeout: jarCallTimeout + 10*time.Second,
	Transport: &http.Transport{
		Proxy:               nil,
		DisableCompression:  true,
		ForceAttemptHTTP2:   false,
		MaxIdleConnsPerHost: 4,
		IdleConnTimeout:     30 * time.Second,
		DialContext: (&net.Dialer{
			Timeout: 2 * time.Second,
		}).DialContext,
	},
}

// jarHTTPCall 经本地 HTTP 通道调用 Kotlin 宿主；响应体与
// JNI 通道一致（成功 JSON 字符串，失败 jarErrorPrefix 前缀）。
func jarHTTPCall(payload string) (string, error) {
	jarHostEndpoint.Lock()
	address, token := jarHostEndpoint.url, jarHostEndpoint.token
	jarHostEndpoint.Unlock()
	if address == "" {
		return "", errJarHostNoEndpoint
	}
	request, err := http.NewRequest(http.MethodPost, address+"/jar",
		bytes.NewReader([]byte(payload)))
	if err != nil {
		return "", err
	}
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set("X-Jar-Token", token)
	response, err := jarHTTPClient.Do(request)
	if err != nil {
		var opErr *net.OpError
		if errors.As(err, &opErr) && opErr.Op == "dial" {
			return "", fmt.Errorf("%w：%v", errJarHostConnect, err)
		}
		// 超时/执行中断连：宿主可能已在执行，不回落重跑。
		return "", err
	}
	defer response.Body.Close()
	// 多读 1 字节判超限：静默截断只会变成「不是 JSON」，
	// 且超限响应不回落 JNI 重跑（宿主已执行）。
	body, err := io.ReadAll(io.LimitReader(response.Body, jarMaxResultBytes+1))
	if err != nil {
		return "", err
	}
	if len(body) > jarMaxResultBytes {
		return "", fmt.Errorf("JAR 爬虫返回过大（超过 %d MB），已拒绝", jarMaxResultBytes>>20)
	}
	if response.StatusCode != http.StatusOK {
		// Kotlin 侧只在执行前返回非 200（403），回落安全。
		return "", fmt.Errorf("%w：宿主返回 %d",
			errJarHostConnect, response.StatusCode)
	}
	raw := string(body)
	if strings.HasPrefix(raw, jarErrorPrefix) {
		return "", errors.New(strings.TrimSpace(strings.TrimPrefix(raw, jarErrorPrefix)))
	}
	return raw, nil
}

// jarHostCall 是 host.jarCall 的宿主实现（module_host.go 接线）。
// 入参为 jarCallRequest 的 JSON；返回 TVBox 方法原始返回值的
// JSON 字符串（字段映射在生成的 JS 里做）。
func jarHostCall(ctx context.Context, moduleID, requestJSON string) (string, error) {
	var request jarCallRequest
	if err := json.Unmarshal([]byte(requestJSON), &request); err != nil {
		return "", errors.New("JAR 调用请求无效")
	}
	if !jarCallMethods[request.Method] {
		return "", fmt.Errorf("JAR 调用方法 %q 不支持", request.Method)
	}
	if request.ClassName == "" || !isHTTPOrigin(request.Jar) || isLocalOrPrivateAddress(request.Jar) {
		return "", errors.New("JAR 源配置无效（缺少类名或 jar 地址不是公网 http(s)）")
	}
	if !jarRuntimeSupported {
		return "", errors.New(jarUnavailableMessage)
	}
	if request.Args == nil {
		request.Args = []json.RawMessage{}
	}
	request.ModuleID = moduleID
	return jarCallCached(ctx, request)
}

// jarRuntimeCallFn 是可替换的宿主调用入口（测试注入假宿主）；
// 生产即平台实现 jarRuntimeCall（安卓 HTTP/JNI、其他平台报错）。
var jarRuntimeCallFn = jarRuntimeCall

// JAR 结果短缓存 + 单飞 + 首分类预取：打开 JAR 源的串行链是
// categories() 的 homeContent 与紧接着 catalogPage 的
// categoryContent（同实例在 Kotlin 侧串行、各自一次网络往返），
// TVBox 因 home 直出列表显得秒出。这里：
//   - homeContent/homeVideoContent 缓存 3 分钟、categoryContent
//     第 1 页缓存 90 秒（跨 JS 实例，JS 层 homeCache 只在单个
//     goja 实例内有效）；重进源/切回分类直接命中；
//   - 同键并发调用单飞合并，只执行一次爬虫；
//   - homeContent 返回后后台预取第一个分类第 1 页（用户打开
//     源默认就落在首分类），catalogPage 到达时多半已在缓存或
//     正在单飞中，省掉 Dart 渲染间隔那段串行等待。
// 强制刷新（JS 传 fresh）跳过读缓存并失效该模块分类缓存。
// detail/search/playerContent 不缓存不合并（时效/签名敏感）。
const (
	jarHomeCacheTTL     = 10 * time.Minute
	jarCategoryCacheTTL = 5 * time.Minute
	jarCacheMaxEntries  = 192
	jarCacheMaxBytes    = 16 << 20
	jarCacheMaxItem     = 2 << 20
)

type jarCacheEntry struct {
	moduleID string
	raw      string
	expires  time.Time
}

type jarFlight struct {
	done chan struct{}
	raw  string
	err  error
}

var jarCacheState struct {
	sync.Mutex
	entries map[string]jarCacheEntry
	flights map[string]*jarFlight
	bytes   int
}

// jarPrefetchSlots 限制后台预取并发，预取永远让位于用户调用
// （槽满直接放弃，不排队）。
var jarPrefetchSlots = make(chan struct{}, 2)

// jarCacheTTL 返回该请求可缓存时长；0 表示不缓存。
func jarCacheTTL(request jarCallRequest) time.Duration {
	switch request.Method {
	case "homeContent", "homeVideoContent":
		return jarHomeCacheTTL
	case "categoryContent":
		// 只缓存第 1 页（args[1] 是页码字符串）。
		if len(request.Args) >= 2 {
			var page string
			if json.Unmarshal(request.Args[1], &page) == nil && page == "1" {
				return jarCategoryCacheTTL
			}
		}
	}
	return 0
}

func jarCacheKey(request jarCallRequest) string {
	// Fresh 不入键：刷新与普通调用共享同一缓存槽。
	request.Fresh = false
	// Args 归一化后再入键：预取构造的 args 与 JS
	// JSON.stringify 的转义形态可能不同（如 & 的 \u0026），
	// 不归一化预取就命中不了用户调用的缓存槽。
	for index, arg := range request.Args {
		var value any
		if json.Unmarshal(arg, &value) == nil {
			if normalized, err := json.Marshal(value); err == nil {
				request.Args[index] = normalized
			}
		}
	}
	payload, _ := json.Marshal(request)
	sum := sha256.Sum256(payload)
	return hex.EncodeToString(sum[:])
}

func jarCallCached(ctx context.Context, request jarCallRequest) (string, error) {
	// 占位「全部」页在 home.list 为空时还会跑 homeVideoContent，
	// 与 categories 的 homeContent、首分类 categoryContent 在
	// 同一 Spider 实例锁上串行三连。home 已有分类时占位页
	// 内容注定被首分类替换，直接回空页省一次爬虫往返。
	if request.Method == "homeVideoContent" && !request.Fresh {
		homeReq := request
		homeReq.Method = "homeContent"
		homeReq.Args = []json.RawMessage{json.RawMessage("false")}
		jarCacheState.Lock()
		entry, ok := jarCacheState.entries[jarCacheKey(homeReq)]
		jarCacheState.Unlock()
		if ok && time.Now().Before(entry.expires) {
			var home struct {
				Class []json.RawMessage `json:"class"`
				List  []json.RawMessage `json:"list"`
			}
			if json.Unmarshal([]byte(entry.raw), &home) == nil &&
				len(home.Class) > 0 && len(home.List) == 0 {
				return `{"list":[]}`, nil
			}
		}
	}
	ttl := jarCacheTTL(request)
	if ttl == 0 {
		return jarExecute(ctx, request)
	}
	key := jarCacheKey(request)
	now := time.Now()
	jarCacheState.Lock()
	if jarCacheState.entries == nil {
		jarCacheState.entries = map[string]jarCacheEntry{}
		jarCacheState.flights = map[string]*jarFlight{}
	}
	if !request.Fresh {
		if entry, ok := jarCacheState.entries[key]; ok && now.Before(entry.expires) {
			raw := entry.raw
			jarCacheState.Unlock()
			jarMaybePrefetch(request, raw)
			return raw, nil
		}
	}
	if flight, ok := jarCacheState.flights[key]; ok && !request.Fresh {
		// 单飞跟随：等领队结果，不重复执行爬虫。领队 ctx
		// 取消时跟随者拿到同一错误（并发同键 + 领队取消的
		// 极小概率，可接受；预取领队用后台 ctx 不受影响）。
		jarCacheState.Unlock()
		select {
		case <-flight.done:
			if flight.err == nil {
				jarMaybePrefetch(request, flight.raw)
			}
			return flight.raw, flight.err
		case <-ctx.Done():
			return "", ctx.Err()
		}
	}
	flight := &jarFlight{done: make(chan struct{})}
	jarCacheState.flights[key] = flight
	jarCacheState.Unlock()

	raw, err := jarExecute(ctx, request)

	jarCacheState.Lock()
	if jarCacheState.flights[key] == flight {
		delete(jarCacheState.flights, key)
	}
	if err == nil {
		if request.Fresh && request.Method == "homeContent" {
			jarInvalidateModuleLocked(request.ModuleID, key)
		}
		jarStoreCacheLocked(key, request.ModuleID, raw, ttl)
	}
	flight.raw, flight.err = raw, err
	close(flight.done)
	jarCacheState.Unlock()
	if err == nil {
		jarMaybePrefetch(request, raw)
	}
	return raw, err
}

// jarStoreCacheLocked 写入缓存并守住条数/总字节上限
// （超大单条不缓存；满时先清过期，再按最早过期淘汰）。
func jarStoreCacheLocked(key, moduleID, raw string, ttl time.Duration) {
	if len(raw) > jarCacheMaxItem {
		return
	}
	if old, ok := jarCacheState.entries[key]; ok {
		jarCacheState.bytes -= len(old.raw)
		delete(jarCacheState.entries, key)
	}
	for len(jarCacheState.entries) >= jarCacheMaxEntries ||
		jarCacheState.bytes+len(raw) > jarCacheMaxBytes {
		victimKey := ""
		var victim jarCacheEntry
		for candidateKey, candidate := range jarCacheState.entries {
			if victimKey == "" || candidate.expires.Before(victim.expires) {
				victimKey, victim = candidateKey, candidate
			}
		}
		if victimKey == "" {
			break
		}
		jarCacheState.bytes -= len(victim.raw)
		delete(jarCacheState.entries, victimKey)
	}
	jarCacheState.entries[key] = jarCacheEntry{
		moduleID: moduleID,
		raw:      raw,
		expires:  time.Now().Add(ttl),
	}
	jarCacheState.bytes += len(raw)
}

// jarInvalidateModuleLocked 失效某模块除 keepKey 外的缓存
// （强制刷新 home 后分类列表随之重取）。
func jarInvalidateModuleLocked(moduleID, keepKey string) {
	for key, entry := range jarCacheState.entries {
		if entry.moduleID == moduleID && key != keepKey {
			jarCacheState.bytes -= len(entry.raw)
			delete(jarCacheState.entries, key)
		}
	}
}

// jarMaybePrefetch 在 homeContent 成功后后台预取首分类第 1 页。
// 已缓存/单飞中时 jarCallCached 直接命中或合并，近乎零成本；
// 预取失败静默（用户真打开时照常执行并报错）。
func jarMaybePrefetch(request jarCallRequest, homeRaw string) {
	if request.Method != "homeContent" {
		return
	}
	var home struct {
		Class []struct {
			TypeID json.RawMessage `json:"type_id"`
		} `json:"class"`
	}
	if json.Unmarshal([]byte(homeRaw), &home) != nil || len(home.Class) == 0 {
		return
	}
	// type_id 可能是字符串或数字，统一成 JS catalogPage 传的
	// 字符串形态，与用户调用的缓存键一致。
	var tid string
	if json.Unmarshal(home.Class[0].TypeID, &tid) != nil {
		var number json.Number
		decoder := json.NewDecoder(strings.NewReader(string(home.Class[0].TypeID)))
		decoder.UseNumber()
		if decoder.Decode(&number) != nil {
			return
		}
		tid = number.String()
	}
	if tid == "" {
		return
	}
	select {
	case jarPrefetchSlots <- struct{}{}:
	default:
		return
	}
	prefetch := request
	prefetch.Method = "categoryContent"
	prefetch.Fresh = false
	tidJSON, _ := json.Marshal(tid)
	prefetch.Args = []json.RawMessage{tidJSON, json.RawMessage(`"1"`),
		json.RawMessage(`false`), json.RawMessage(`{}`)}
	go func() {
		defer func() { <-jarPrefetchSlots }()
		ctx, cancel := context.WithTimeout(context.Background(),
			jarCallTimeout+10*time.Second)
		defer cancel()
		_, _ = jarCallCached(ctx, prefetch)
	}()
}

// jarExecute 真正执行一次宿主调用（in-flight 门 + 超时 +
// 结果校验），缓存/单飞层在其外。
func jarExecute(ctx context.Context, request jarCallRequest) (string, error) {
	payload, err := json.Marshal(request)
	if err != nil {
		return "", err
	}
	// in-flight 门：超时/取消后宿主 goroutine 仍在执行
	// （爬虫同步跑完才返回），无门时反复超时会堆积无限
	// goroutine 与宿主线程。槽位在 goroutine 真正结束时
	// 才释放；满时等 ctx 取消，不再新起执行。
	select {
	case jarInFlight <- struct{}{}:
	case <-ctx.Done():
		return "", ctx.Err()
	}
	type outcome struct {
		raw string
		err error
	}
	done := make(chan outcome, 1)
	go func() {
		defer func() { <-jarInFlight }()
		raw, callErr := jarRuntimeCallFn(string(payload))
		done <- outcome{raw, callErr}
	}()
	timer := time.NewTimer(jarCallTimeout)
	defer timer.Stop()
	select {
	case result := <-done:
		if result.err != nil {
			return "", result.err
		}
		if len(result.raw) > jarMaxResultBytes {
			return "", fmt.Errorf("JAR 爬虫 %s 返回过大（超过 %d MB），已拒绝",
				request.Method, jarMaxResultBytes>>20)
		}
		raw := strings.TrimSpace(result.raw)
		if raw == "" {
			raw = "{}"
		}
		if !json.Valid([]byte(raw)) {
			return "", fmt.Errorf("JAR 爬虫 %s 返回的不是 JSON", request.Method)
		}
		return raw, nil
	case <-timer.C:
		return "", fmt.Errorf("JAR 爬虫执行超时（%s，%d 秒）", request.Method, int(jarCallTimeout.Seconds()))
	case <-ctx.Done():
		return "", ctx.Err()
	}
}

func jarModuleJS(name, className, jarAddress, jarMD5, extend, siteKey string, filterable bool) string {
	replacer := strings.NewReplacer(
		"__JAR_NAME__", jsonString(name),
		"__JAR_CLASS__", jsonString(className),
		"__JAR_URL__", jsonString(jarAddress),
		"__JAR_MD5__", jsonString(jarMD5),
		"__JAR_EXTEND__", jsonString(extend),
		"__JAR_SITE_KEY__", jsonString(siteKey),
		"__JAR_FILTERABLE__", map[bool]string{true: "true", false: "false"}[filterable],
		"__JAR_UNAVAILABLE__", jsonString(jarUnavailableMessage),
	)
	return replacer.Replace(jarModuleJSTemplate)
}

func jsonString(value string) string {
	encoded, _ := json.Marshal(value)
	return string(encoded)
}

// jarModuleJSTemplate 与 PY 源模板同构：TVBox dict -> guo 接口
// 映射完全一致，只是执行经 host.jarCall 交给安卓 DexClassLoader
// 宿主。改映射时与 module_py_source.go 的模板保持同步。
const jarModuleJSTemplate = `// 由 TVBox JAR 爬虫站点自动转换（映果安卓 JAR 支持）。
// 爬虫执行经 host.jarCall 交给安卓宿主（DexClassLoader 加载
// spider jar）；本文件只做 TVBox dict 到 guo 模块接口的字段
// 映射。非安卓平台入口抛明确错误。
const JAR_NAME = __JAR_NAME__;
const JAR_CLASS = __JAR_CLASS__;
const JAR_URL = __JAR_URL__;
const JAR_MD5 = __JAR_MD5__;
const JAR_EXTEND = __JAR_EXTEND__;
const JAR_SITE_KEY = __JAR_SITE_KEY__;
const JAR_FILTERABLE = __JAR_FILTERABLE__;
const JAR_UNAVAILABLE = __JAR_UNAVAILABLE__;

let homeCache = null;
let homeCacheAt = 0;

function jarCall(method, args, fresh) {
  if (typeof host.jarCall !== "function") {
    throw new Error(JAR_UNAVAILABLE);
  }
  let raw;
  try {
    raw = host.jarCall(JSON.stringify({
      jar: JAR_URL, md5: JAR_MD5, className: JAR_CLASS,
      extend: JAR_EXTEND, siteKey: JAR_SITE_KEY, method: method, args: args,
      fresh: !!fresh,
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
  const title = text(item.vod_name) || JAR_NAME;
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
  const hasMore = pageCount > 0 ? page < pageCount : false;
  return { items: items, hasMore: hasMore };
}

function homeResult(force) {
  // 与 Go 层 home 缓存同为 3 分钟；force（用户刷新）绕过
  // 两层缓存重取。Go 层另有跨实例缓存与首分类预取。
  if (!force && homeCache && Date.now() - homeCacheAt < 600000) {
    return homeCache;
  }
  // 筛选条件本层不展示（catalogPage extend 恒 {}），恒传
  // false：传 true 时部分爬虫（Amns 系）会额外拉筛选接口，
  // 空响应直接 Gson End of input 整源打不开；且 Go 预取/
  // home 快捷键都按 false 构造，传 true 永不命中还要串行
  // 多跑一遍。JAR_FILTERABLE 仅保留配置信息不再下传。
  homeCache = jarCall("homeContent", [false], !!force);
  homeCacheAt = Date.now();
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
  validCategory() {
    return true;
  },

  categories(force) {
    const home = homeResult(!!force);
    const classes = Array.isArray(home.class) ? home.class : [];
    const categories = classes
      .filter((item) => item && text(item.type_name) !== "")
      .map((item) => ({
        id: encodeURIComponent(text(item.type_id)),
        name: text(item.type_name),
      }));
    if (categories.length === 0) {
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
      return pageOf(jarCall("homeVideoContent", []), 1);
    }
    let tid = category;
    try { tid = decodeURIComponent(category); } catch (e) { /* 原样透传 */ }
    return pageOf(
      jarCall("categoryContent", [tid, String(page), false, {}]), page);
  },

  search(page, query) {
    if (!text(query)) return { items: [], hasMore: false };
    return pageOf(jarCall("searchContent", [query, false, String(page)]), page);
  },

  detail(sourceId) {
    const result = jarCall("detailContent", [[sourceId]]);
    const list = Array.isArray(result.list) ? result.list : [];
    if (list.length === 0) {
      throw new Error(JAR_NAME + " 未返回详情");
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
      throw new Error(JAR_NAME + " 剧集标识无效，请重新打开详情");
    }
    const result = jarCall("playerContent", [flag, episodeId, []]);
    let url = result.url;
    const variants = [];
    if (Array.isArray(url)) {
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
    let header = result.header && typeof result.header === "object"
      ? result.header : {};
    const needParse = result.parse === 1 || result.parse === "1" ||
      result.jx === 1 || result.jx === "1";
    if (!url) {
      throw new Error(JAR_NAME + " 未返回播放地址");
    }
    if (needParse && !direct) {
      // parse=1 解析页：安卓宿主隐藏 WebView 嗅探直链
      // （花卷等），嗅到的 referer/cookie 并入 header。
      const sniffed = jarCall("sniff", [url, header]);
      if (!text(sniffed.url)) {
        throw new Error(JAR_NAME + " 解析页未嗅探到直链");
      }
      url = text(sniffed.url);
      if (sniffed.header && typeof sniffed.header === "object") {
        header = Object.assign({}, header, sniffed.header);
      }
    }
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
