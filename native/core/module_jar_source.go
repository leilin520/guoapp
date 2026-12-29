package core

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"runtime"
	"strings"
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

const jarSourceVersion = "1.0.0"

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
	Method    string            `json:"method"`
	Args      []json.RawMessage `json:"args"`
	// ModuleID 由 Go 宿主填入（JS 不传），Kotlin 侧按它缓存
	// Spider 实例，保留 init 状态。
	ModuleID string `json:"moduleId,omitempty"`
}

var jarCallMethods = map[string]bool{
	"homeContent":      true,
	"homeVideoContent": true,
	"categoryContent":  true,
	"detailContent":    true,
	"searchContent":    true,
	"playerContent":    true,
}

// jarCallTimeout 与 PY 运行时一致：爬虫网络请求再慢也该在
// 一分钟内返回，超时先报错（Kotlin 侧实例锁可能仍被占，
// 后续调用排队，重启应用可恢复）。
const jarCallTimeout = 55 * time.Second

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
func convertJarSite(name, className, jarAddress, jarMD5, extend string, searchable int) (manifest, code []byte, err error) {
	name = cleanSourceName(name)
	if name == "" {
		name = className
	}
	if className == "" || jarAddress == "" {
		return nil, nil, errors.New("JAR 站点缺少爬虫类名或 spider jar 地址")
	}
	seed := jarAddress + "\x00" + className + "\x00" + extend + "\x00" + name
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
	code = []byte(jarModuleJS(name, className, jarAddress, jarMD5, extend))
	if len(code) > moduleEntryBytes {
		return nil, nil, fmt.Errorf("JAR 源转换后超过 %d MB，无法安装", moduleEntryBytes>>20)
	}
	if _, parseErr := parseModule(manifestJSON, code); parseErr != nil {
		return nil, nil, fmt.Errorf("JAR 源转换失败：%w", parseErr)
	}
	return manifestJSON, code, nil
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
	payload, err := json.Marshal(request)
	if err != nil {
		return "", err
	}
	type outcome struct {
		raw string
		err error
	}
	done := make(chan outcome, 1)
	go func() {
		raw, callErr := jarRuntimeCall(string(payload))
		done <- outcome{raw, callErr}
	}()
	timer := time.NewTimer(jarCallTimeout)
	defer timer.Stop()
	select {
	case result := <-done:
		if result.err != nil {
			return "", result.err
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

func jarModuleJS(name, className, jarAddress, jarMD5, extend string) string {
	replacer := strings.NewReplacer(
		"__JAR_NAME__", jsonString(name),
		"__JAR_CLASS__", jsonString(className),
		"__JAR_URL__", jsonString(jarAddress),
		"__JAR_MD5__", jsonString(jarMD5),
		"__JAR_EXTEND__", jsonString(extend),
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
const JAR_UNAVAILABLE = __JAR_UNAVAILABLE__;

let homeCache = null;

function jarCall(method, args) {
  if (typeof host.jarCall !== "function") {
    throw new Error(JAR_UNAVAILABLE);
  }
  let raw;
  try {
    raw = host.jarCall(JSON.stringify({
      jar: JAR_URL, md5: JAR_MD5, className: JAR_CLASS,
      extend: JAR_EXTEND, method: method, args: args,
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

function homeResult() {
  if (homeCache) return homeCache;
  homeCache = jarCall("homeContent", [false]);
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

  categories() {
    const home = homeResult();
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
    if (!url || ((result.parse === 1 || result.jx === 1) && !direct)) {
      throw new Error(JAR_NAME + " 返回的是解析页（parse=1），当前不支持 WebView 解析");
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
