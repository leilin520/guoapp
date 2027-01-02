package core

// 落雪音乐（LX Music）自定义源支持（lei 2027-01-02）。
//
// 落雪源本身只负责取链：脚本通过 globalThis.lx 注册 request
// 事件，宿主以 {source, action, info} 调用，action 只有
// musicUrl（local 源另有 lyric/pic），source 是平台 key
// （kw/kg/tx/wy/mg/local），info.musicInfo 是宿主搜索得到的
// 歌曲信息（songmid/hash/copyrightId 等平台标识），info.type
// 是音质（128k/320k/flac/flac24bit 等源声明值）。
// 搜索/榜单/歌词是宿主的活（落雪桌面版内置五平台搜索），
// 本端在转换 wrapper 里补齐：五平台公开搜索接口 + 热歌榜 +
// 平台歌词接口，取链交给源脚本。脚本经 lx.request 发网
// （同步回调 host.fetch），utils.crypto/buffer 用 host 工具
// 实现（含 ECB 原始分块）。handler 返回 Promise，靠
// moduleInvoker 的轮询排空微任务落定（见 module_script.go）。
//
// 限制：平台搜索/榜单/歌词接口是各平台公开接口，可能随
// 平台改版失效（VM 实测网易云/酷我搜索可用，QQ/酷狗/咪咕
// 从 VM 出口被拦、真机待验）；源脚本的后端可用性、音质与
// 账号 cookie（@tx_cookie/@wy_cookie 头注释）由源自带，
// 本端不内置任何取链后端。

import (
	"encoding/json"
	"fmt"
	"regexp"
	"strings"

	"github.com/dop251/goja"
)

const convertedKindLX = "lx"

var (
	lxGlobalPattern  = regexp.MustCompile(`globalThis\s*\.\s*lx\b|window\s*\.\s*lx\b`)
	lxEventPattern   = regexp.MustCompile(`EVENT_NAMES\s*\.\s*(request|inited)|\bon\s*\(\s*['"]request['"]`)
	lxHeaderPattern  = regexp.MustCompile(`(?s)^\s*/\*(!|\*)\s*(.*?)\*/`)
	lxHeaderFieldPat = regexp.MustCompile(`(?m)^\s*\*\s*@(\w+)\s+(.+?)\s*$`)
)

// looksLikeLXSource 识别落雪自定义源：用 globalThis.lx 且注册
// request/inited 事件。普通 JS 爬虫源不会碰 lx 全局。
func looksLikeLXSource(source string) bool {
	return lxGlobalPattern.MatchString(source) && lxEventPattern.MatchString(source)
}

type lxScriptInfo struct {
	Name        string `json:"name"`
	Description string `json:"description"`
	Version     string `json:"version"`
	Author      string `json:"author"`
	Homepage    string `json:"homepage"`
}

// parseLXScriptInfo 解析脚本头块注释的 @name 等字段（落雪约定
// 头注释在文件最前面，/*! 或 /** 均可）。
func parseLXScriptInfo(source string) lxScriptInfo {
	var info lxScriptInfo
	match := lxHeaderPattern.FindStringSubmatch(source)
	if match == nil {
		return info
	}
	for _, field := range lxHeaderFieldPat.FindAllStringSubmatch(match[2], -1) {
		value := strings.TrimSpace(field[2])
		switch field[1] {
		case "name":
			info.Name = value
		case "description":
			info.Description = value
		case "version":
			info.Version = value
		case "author":
			info.Author = value
		case "homepage":
			info.Homepage = value
		}
	}
	return info
}

// convertLXSourceNamed 把落雪源 JS 转成标准 guo 模块：原源码
// 内嵌进 config，运行时 wrapper 提供 lx 宿主环境并适配
// categories/catalogPage/search/detail/resolveMedia。
func convertLXSourceNamed(source, origin, name string) ([]byte, error) {
	if _, err := goja.Compile("lx-source", "(function() {\n"+source+"\n})", true); err != nil {
		return nil, fmt.Errorf("落雪源语法无法解析：%w", err)
	}
	info := parseLXScriptInfo(source)
	if cleanSourceName(name) == "" {
		name = info.Name
	}
	if cleanSourceName(name) == "" {
		name = originFileName(origin)
	}
	if cleanSourceName(name) == "" {
		name = "落雪音乐源"
	}
	description := info.Description
	if description == "" {
		description = "落雪音乐自定义源（取链由源脚本负责，搜索/榜单/歌词走五平台公开接口）。"
	} else {
		description += "（落雪音乐源）"
	}
	config := lxSourceConfig{
		Kind:        convertedKindLX,
		Name:        cleanSourceName(name),
		Source:      source,
		Info:        info,
		StaticHosts: extractSourceHosts(source),
	}
	configJSON, err := json.Marshal(config)
	if err != nil {
		return nil, err
	}
	code := strings.Replace(lxSourceWrapper, "__CONFIG_JSON__", string(configJSON), 1)
	if len(code) > moduleEntryBytes {
		return nil, fmt.Errorf("转换后的 %s 超过 %d MB，源文件过大", moduleEntry, moduleEntryBytes>>20)
	}
	httpsOnly := false
	manifest := convertedManifest{
		ID:                convertedModuleID(convertedKindLX, config.Name, firstExtractedHost(source)),
		Name:              config.Name,
		Version:           "1.0.0",
		Description:       description,
		Runtime:           moduleRuntimeJS,
		API:               2,
		Adult:             false,
		Hosts:             config.StaticHosts,
		DynamicHosts:      &ModuleDynamicHosts{Mode: dynamicHostModeScript, Max: dynamicHostsMaxLimit, HTTPSOnly: &httpsOnly, IncludeSubdomains: true},
		Capabilities:      []string{"search"},
		AllowEmptyCatalog: true,
		ConvertedFrom:     "lx",
	}
	if info.Version != "" {
		manifest.Version = info.Version
	}
	manifestJSON, err := json.MarshalIndent(manifest, "", "  ")
	if err != nil {
		return nil, err
	}
	return zipModulePackage(manifestJSON, []byte(code))
}

type lxSourceConfig struct {
	Kind        string       `json:"kind"`
	Name        string       `json:"name"`
	Source      string       `json:"source"`
	Info        lxScriptInfo `json:"info"`
	StaticHosts []string     `json:"staticHosts"`
}

// lxSourceWrapper 是落雪源的运行时宿主：提供 globalThis.lx
// （request/on/send/utils/env/version/currentScriptInfo）、
// console 与定时器队列，执行原脚本后把五平台搜索/榜单/歌词
// 与源的 musicUrl 取链适配成 guo 模块导出。原源码内嵌在
// __config.source。JS 里不用反引号（Go raw string 内嵌）。
const lxSourceWrapper = `
// 由映果转换安装生成：落雪音乐（LX Music）自定义源宿主。
var __config = __CONFIG_JSON__;
var __PC_UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36";

function __str(value) {
  if (value === undefined || value === null) return "";
  return String(value);
}
function __trim(value) { return __str(value).replace(/^\s+|\s+$/g, ""); }
function __isObject(value) { return !!value && typeof value === "object" && !Array.isArray(value); }
function __parseMaybeJSON(value) {
  if (typeof value !== "string") return value;
  var text = __trim(value);
  if (text.charAt(0) === "{" || text.charAt(0) === "[") {
    try { return JSON.parse(text); } catch (e) { return value; }
  }
  return value;
}
function __hostname(rawURL) {
  try { return __str(host.parseUrl(__str(rawURL)).hostname).toLowerCase(); }
  catch (e) { return ""; }
}
function __ensureHost(rawURL) {
  var hostname = __hostname(rawURL);
  if (!hostname) return;
  var hosts = __config.staticHosts || [];
  for (var i = 0; i < hosts.length; i++) {
    var pattern = __str(hosts[i]).toLowerCase();
    if (pattern === hostname) return;
    if (pattern.indexOf("*.") === 0 && hostname.length > pattern.length - 1 &&
        hostname.slice(hostname.length - pattern.length + 1) === pattern.slice(1)) return;
  }
  if (typeof host.setDynamicHosts !== "function") return;
  try {
    var current = host.dynamicHosts() || [];
    for (var j = 0; j < current.length; j++) {
      if (current[j] === hostname) return;
      if (hostname.length > current[j].length &&
          hostname.slice(hostname.length - current[j].length - 1) === "." + current[j]) return;
    }
    var next = current.slice();
    next.push(hostname);
    while (next.length > 8) next.shift();
    host.setDynamicHosts(next);
  } catch (e) {}
}
function __flattenHeaders(raw) {
  var out = {};
  if (!raw) return out;
  for (var key in raw) {
    if (!Object.prototype.hasOwnProperty.call(raw, key)) continue;
    var value = raw[key];
    out[key] = Array.isArray(value) ? value.join(", ") : __str(value);
  }
  return out;
}
function __headerValue(headers, name) {
  var lower = name.toLowerCase();
  for (var key in headers) {
    if (key.toLowerCase() === lower) return headers[key];
  }
  return "";
}

// __fetch 同步请求：返回 {status, headers, body, url}，body 为
// 文本（binary 时为 Uint8Array）。网络层失败抛错，HTTP 状态
// 不抛（anyStatus），与落雪 lx.request 的 resp 语义对齐。
function __fetch(rawURL, options) {
  options = options || {};
  var url = __trim(rawURL);
  var headers = {};
  var rawHeaders = options.headers || options.header || {};
  if (__isObject(rawHeaders)) {
    for (var key in rawHeaders) {
      if (Object.prototype.hasOwnProperty.call(rawHeaders, key) &&
          rawHeaders[key] !== undefined && rawHeaders[key] !== null) {
        headers[key] = __str(rawHeaders[key]);
      }
    }
  }
  if (!__headerValue(headers, "user-agent")) headers["User-Agent"] = __PC_UA;
  var body = undefined;
  var form = options.form || options.formData;
  if (form && __isObject(form)) {
    var pairs = [];
    for (var fkey in form) {
      if (Object.prototype.hasOwnProperty.call(form, fkey)) {
        pairs.push(encodeURIComponent(fkey) + "=" + encodeURIComponent(__str(form[fkey])));
      }
    }
    body = pairs.join("&");
    if (!__headerValue(headers, "content-type")) {
      headers["Content-Type"] = "application/x-www-form-urlencoded";
    }
  } else if (options.body !== undefined && options.body !== null && options.body !== "") {
    if (typeof options.body === "object" && !(options.body instanceof Uint8Array)) {
      var contentType = __headerValue(headers, "content-type").toLowerCase();
      if (contentType.indexOf("application/x-www-form-urlencoded") >= 0) {
        var bpairs = [];
        for (var bkey in options.body) {
          if (Object.prototype.hasOwnProperty.call(options.body, bkey)) {
            bpairs.push(encodeURIComponent(bkey) + "=" + encodeURIComponent(__str(options.body[bkey])));
          }
        }
        body = bpairs.join("&");
      } else {
        body = JSON.stringify(options.body);
        if (!contentType) headers["Content-Type"] = "application/json";
      }
    } else {
      body = options.body;
    }
  }
  var timeoutMs = 30000;
  if (options.timeout) {
    var timeout = Number(options.timeout);
    if (timeout > 0) timeoutMs = timeout <= 180 ? timeout * 1000 : timeout;
    if (timeoutMs > 55000) timeoutMs = 55000;
  }
  __ensureHost(url);
  var response = host.fetch({
    method: __str(options.method || "GET").toUpperCase(),
    url: url,
    headers: headers,
    body: body,
    binary: !!options.binary,
    timeoutMs: timeoutMs,
    followRedirects: true,
    anyStatus: true
  });
  return {
    status: Number(response.status || 0),
    headers: __flattenHeaders(response.headers),
    body: response.body,
    url: __str(response.url || url)
  };
}
function __fetchJSON(url, options) {
  var response = __fetch(url, options);
  var data = __parseMaybeJSON(response.body);
  if (!__isObject(data) && !Array.isArray(data)) {
    throw new Error("接口返回不是 JSON（HTTP " + response.status + "）");
  }
  return data;
}

// ---- 定时器队列：goja 无事件循环，setTimeout 回调排队，
// invoker 轮询 Promise 时经 __pumpTimers 逐批执行。 ----
var __timers = [];
var __timerSeq = 0;
function __setTimer(callback, delay, interval) {
  var id = ++__timerSeq;
  if (typeof callback === "function") {
    __timers.push({ id: id, callback: callback, interval: !!interval, cancelled: false });
  }
  return id;
}
function __clearTimer(id) {
  for (var i = 0; i < __timers.length; i++) {
    if (__timers[i].id === id) __timers[i].cancelled = true;
  }
}
globalThis.__pumpTimers = function () {
  var batch = __timers;
  __timers = [];
  for (var i = 0; i < batch.length; i++) {
    if (batch[i].cancelled) continue;
    try { batch[i].callback(); } catch (e) {}
    if (batch[i].interval && !batch[i].cancelled) __timers.push(batch[i]);
  }
};
if (typeof globalThis.setTimeout !== "function") {
  globalThis.setTimeout = function (callback, delay) { return __setTimer(callback, delay, false); };
  globalThis.clearTimeout = __clearTimer;
  globalThis.setInterval = function (callback, delay) { return __setTimer(callback, delay, true); };
  globalThis.clearInterval = __clearTimer;
}
if (typeof globalThis.console !== "object" || !globalThis.console) {
  globalThis.console = { log: function () {}, info: function () {}, warn: function () {}, error: function () {}, debug: function () {} };
}

// ---- lx.utils：crypto/buffer 子集（host 工具实现） ----
function __toBytes(value) {
  if (value instanceof Uint8Array) return value;
  if (Array.isArray(value)) return new Uint8Array(value);
  return host.utf8Encode(__str(value));
}
function __pkcs7Pad(bytes) {
  var pad = 16 - (bytes.length % 16);
  var out = new Uint8Array(bytes.length + pad);
  out.set(bytes);
  for (var i = bytes.length; i < out.length; i++) out[i] = pad;
  return out;
}
function __pkcs7Unpad(bytes) {
  if (!bytes.length) return bytes;
  var pad = bytes[bytes.length - 1];
  if (pad < 1 || pad > 16 || pad > bytes.length) return bytes;
  return bytes.slice(0, bytes.length - pad);
}
var __lxUtils = {
  crypto: {
    md5: function (str) { return host.hexEncode(host.md5(__toBytes(str))); },
    aesEncrypt: function (data, mode, key, iv) {
      var plain = __pkcs7Pad(__toBytes(data));
      var keyBytes = __toBytes(key);
      mode = __str(mode).toLowerCase();
      if (mode.indexOf("ecb") >= 0) return host.aesEcbEncrypt(keyBytes, plain);
      return host.aesCbcEncrypt(keyBytes, __toBytes(iv), plain);
    },
    aesDecrypt: function (data, mode, key, iv) {
      var sealed = __toBytes(data);
      var keyBytes = __toBytes(key);
      mode = __str(mode).toLowerCase();
      var plain = mode.indexOf("ecb") >= 0
        ? host.aesEcbDecrypt(keyBytes, sealed)
        : host.aesCbcDecrypt(keyBytes, __toBytes(iv), sealed);
      return __pkcs7Unpad(plain);
    },
    randomBytes: function (size) { return host.randomBytes(Number(size) || 0); }
  },
  buffer: {
    bufToString: function (buffer, format) {
      var bytes = __toBytes(buffer);
      format = __str(format || "utf8").toLowerCase();
      if (format === "hex") return host.hexEncode(bytes);
      if (format === "base64") return host.base64Encode(bytes);
      return host.utf8Decode(bytes);
    },
    from: function (str, format) {
      format = __str(format || "utf8").toLowerCase();
      if (format === "hex") return host.hexDecode(__str(str));
      if (format === "base64") return host.base64Decode(__str(str));
      return host.utf8Encode(__str(str));
    }
  }
};

// ---- lx 宿主环境与源脚本加载 ----
var __lxHandler = null;
var __lxInited = null;
var __lxLoaded = false;
var __lxLoadError = null;
globalThis.lx = {
  EVENT_NAMES: { request: "request", inited: "inited", updateAlert: "updateAlert" },
  version: "2.0.0",
  env: "mobile",
  currentScriptInfo: {
    name: __config.info.name || __config.name,
    description: __config.info.description || "",
    version: __config.info.version || "",
    author: __config.info.author || "",
    homepage: __config.info.homepage || "",
    rawScript: __config.source
  },
  request: function (url, options, callback) {
    if (typeof options === "function") { callback = options; options = {}; }
    options = options || {};
    try {
      var response = __fetch(url, options);
      var body = response.body;
      // 落雪桌面版 needle 按 content-type 自动解析 JSON。
      if (typeof body === "string" &&
          __headerValue(response.headers, "content-type").toLowerCase().indexOf("json") >= 0) {
        body = __parseMaybeJSON(body);
      }
      callback(null, { statusCode: response.status, headers: response.headers, body: body }, body);
    } catch (e) {
      callback(e instanceof Error ? e : new Error(__str(e && e.message || e)));
    }
    return function () {};
  },
  on: function (eventName, handler) {
    if (eventName === "request") __lxHandler = handler;
    return Promise.resolve();
  },
  send: function (eventName, data) {
    if (eventName === "inited") __lxInited = data || {};
    return Promise.resolve();
  },
  utils: __lxUtils
};
function __ensureLX() {
  if (__lxLoaded) {
    if (__lxLoadError) throw __lxLoadError;
    return;
  }
  __lxLoaded = true;
  try {
    (0, eval)(__config.source);
  } catch (e) {
    __lxLoadError = new Error("落雪源加载失败：" + __str(e && e.message || e));
    throw __lxLoadError;
  }
  if (typeof __lxHandler !== "function") {
    __lxLoadError = new Error("落雪源未注册 request 事件，无法取链");
    throw __lxLoadError;
  }
}
// 源声明的平台（inited.sources），未声明时五平台全开。
var __platformNames = { tx: "QQ音乐", wy: "网易云音乐", kw: "酷我音乐", kg: "酷狗音乐", mg: "咪咕音乐", local: "本地音乐" };
function __platforms() {
  __ensureLX();
  var declared = (__lxInited && __lxInited.sources) || {};
  var list = [];
  var order = ["tx", "wy", "kw", "kg", "mg", "local"];
  for (var i = 0; i < order.length; i++) {
    if (declared[order[i]]) list.push(order[i]);
  }
  if (!list.length) list = ["tx", "wy", "kw", "kg", "mg"];
  return list;
}
function __qualitys(platform) {
  var declared = (__lxInited && __lxInited.sources && __lxInited.sources[platform]) || {};
  var qualitys = declared.qualitys;
  if (Array.isArray(qualitys) && qualitys.length) return qualitys.map(__str);
  return ["128k", "320k", "flac", "flac24bit"];
}
function __actions(platform) {
  var declared = (__lxInited && __lxInited.sources && __lxInited.sources[platform]) || {};
  return Array.isArray(declared.actions) ? declared.actions : ["musicUrl"];
}

// ---- 歌曲条目映射 ----
function __durationLabel(seconds) {
  seconds = Number(seconds) || 0;
  if (seconds <= 0) return "";
  var m = Math.floor(seconds / 60);
  var s = Math.floor(seconds % 60);
  return m + ":" + (s < 10 ? "0" : "") + s;
}
function __songDrama(info) {
  var sourceId = encodeURIComponent(JSON.stringify(info));
  var desc = info.singer || "";
  if (info.albumName) desc = desc ? desc + " · " + info.albumName : info.albumName;
  if (info.cover) __ensureHost(info.cover);
  return {
    id: host.dramaId(sourceId),
    source: host.source,
    sourceId: sourceId,
    title: info.name || "未命名",
    name: info.name || "未命名",
    desc: desc,
    intro: desc,
    cover: info.cover || "",
    coverUrl: info.cover || "",
    remark: __durationLabel(info.duration),
    badge: __platformNames[info.source] || info.source,
    category: __platformNames[info.source] || info.source,
    categoryName: __platformNames[info.source] || info.source,
    contentKind: "audio",
    tags: [info.singer, info.albumName].filter(function (t) { return !!t; })
  };
}
function __decodeInfo(sourceId) {
  var info = JSON.parse(decodeURIComponent(__str(sourceId)));
  if (!__isObject(info) || !info.source) throw new Error("歌曲标识无效，请重新搜索");
  return info;
}

// ---- 五平台搜索（宿主侧，落雪桌面版同款公开接口） ----
function __searchWY(page, query) {
  var offset = (page - 1) * 30;
  var data = __fetchJSON("https://music.163.com/api/cloudsearch/pc?s=" +
    encodeURIComponent(query) + "&type=1&offset=" + offset + "&limit=30",
    { headers: { Referer: "https://music.163.com/" } });
  var songs = (data.result && data.result.songs) || [];
  return songs.map(function (song) {
    var artists = (song.ar || song.artists || []).map(function (a) { return a.name; }).join("/");
    var album = song.al || song.album || {};
    return {
      name: __str(song.name), singer: artists, source: "wy",
      songmid: __str(song.id), id: __str(song.id),
      albumName: __str(album.name), albumId: __str(album.id || ""),
      cover: __str(album.picUrl || ""), duration: Math.round((Number(song.dt || song.duration) || 0) / 1000),
      interval: __durationLabel(Math.round((Number(song.dt || song.duration) || 0) / 1000))
    };
  });
}
function __searchTX(page, query) {
  var url = "https://c.y.qq.com/soso/fcgi-bin/client_search_cp?ct=24&qqmusic_ver=1298&new_json=1" +
    "&remoteplace=txt.yqq.song&t=0&aggr=1&cr=1&catZhida=1&lossless=0&flag_qc=0&p=" + page +
    "&n=30&w=" + encodeURIComponent(query) +
    "&g_tk=5381&loginUin=0&hostUin=0&format=json&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0";
  var data = __fetchJSON(url, { headers: { Referer: "https://y.qq.com/" } });
  var list = (data.data && data.data.song && data.data.song.list) || [];
  return list.map(function (song) {
    var singers = (song.singer || []).map(function (s) { return s.name; }).join("/");
    var album = song.album || {};
    var file = song.file || {};
    return {
      name: __str(song.name), singer: singers, source: "tx",
      songmid: __str(song.mid), id: __str(song.id || song.mid),
      strMediaMid: __str(file.strMediaMid || ""), mediaMid: __str(file.strMediaMid || ""),
      albumName: __str(album.name), albumId: __str(album.mid || ""),
      cover: album.mid ? "https://y.gtimg.cn/music/photo_new/T002R300x300M000" + album.mid + ".jpg" : "",
      duration: Number(song.interval) || 0, interval: __durationLabel(song.interval)
    };
  });
}
function __searchKW(page, query) {
  var url = "http://search.kuwo.cn/r.s?all=" + encodeURIComponent(query) +
    "&ft=music&itemset=web_2013&client=kt&pn=" + (page - 1) + "&rn=30&rformat=json&encoding=utf8";
  var response = __fetch(url);
  // 酷我返回单引号伪 JSON。
  var text = __str(response.body).replace(/'/g, '"');
  var data = __parseMaybeJSON(text);
  var list = (__isObject(data) && data.abslist) || [];
  return list.map(function (song) {
    var rid = __str(song.MUSICRID || "").replace(/^MUSIC_/, "");
    var pic = __str(song.web_albumpic_short || "");
    return {
      name: __str(song.SONGNAME), singer: __str(song.ARTIST), source: "kw",
      songmid: rid, id: rid, rid: rid, musicrid: "MUSIC_" + rid,
      albumName: __str(song.ALBUM), albumId: __str(song.ALBUMID || ""),
      cover: pic ? "https://img1.kuwo.cn/star/albumcover/300/" + pic : "",
      duration: Number(song.DURATION) || 0, interval: __durationLabel(song.DURATION)
    };
  });
}
function __searchKG(page, query) {
  var url = "https://mobilecdnbj.kugou.com/api/v3/search/song?showtype=14&highlight=em&pagesize=30" +
    "&tag_aggr=1&plat=0&sver=5&correct=1&api_ver=1&version=9108&page=" + page +
    "&area_code=1&tag=1&with_res_tag=1&keyword=" + encodeURIComponent(query);
  var data = __fetchJSON(url);
  var list = (data.data && data.data.info) || [];
  return list.map(function (song) {
    var img = __str(song.imgurl || song.album_img || "").replace("{size}", "300");
    return {
      name: __str(song.songname).replace(/<[^>]+>/g, ""),
      singer: __str(song.singername), source: "kg",
      songmid: __str(song.hash), id: __str(song.hash), hash: __str(song.hash),
      albumName: __str(song.album_name), albumId: __str(song.album_id || ""),
      cover: img, duration: Number(song.duration) || 0,
      interval: __durationLabel(song.duration)
    };
  });
}
function __searchMG(page, query) {
  var url = "https://jadeite.migu.cn/music_search/v3/search/searchAll?isCopyright=1&isCorrect=1" +
    "&searchSwitch=" + encodeURIComponent(JSON.stringify({ song: 1, album: 0, singer: 0, tagSong: 0, mvSong: 0, bestShow: 1 })) +
    "&pageSize=30&text=" + encodeURIComponent(query) + "&pageNo=" + page + "&sort=0&sid=USS";
  var data = __fetchJSON(url, { headers: { Referer: "https://music.migu.cn/" } });
  var list = (data.songResultData && data.songResultData.result) || [];
  return list.map(function (song) {
    var singers = (song.singers || []).map(function (s) { return s.name; }).join("/");
    var img = "";
    if (Array.isArray(song.imgItems) && song.imgItems.length) img = __str(song.imgItems[0].img || "");
    return {
      name: __str(song.name), singer: singers, source: "mg",
      songmid: __str(song.copyrightId), id: __str(song.copyrightId),
      copyrightId: __str(song.copyrightId),
      albumName: __str(song.album || ""), albumId: __str(song.albumId || ""),
      cover: img, duration: 0, interval: ""
    };
  });
}
var __searchers = { tx: __searchTX, wy: __searchWY, kw: __searchKW, kg: __searchKG, mg: __searchMG };

// ---- 热歌榜（分类页第一页） ----
function __chartWY(page) {
  var data = __fetchJSON("https://music.163.com/api/playlist/detail?id=3778678",
    { headers: { Referer: "https://music.163.com/" } });
  var tracks = (data.result && data.result.tracks) || [];
  var start = (page - 1) * 30;
  return tracks.slice(start, start + 30).map(function (song) {
    var artists = (song.artists || song.ar || []).map(function (a) { return a.name; }).join("/");
    var album = song.album || song.al || {};
    return {
      name: __str(song.name), singer: artists, source: "wy",
      songmid: __str(song.id), id: __str(song.id),
      albumName: __str(album.name), albumId: __str(album.id || ""),
      cover: __str(album.picUrl || album.blurPicUrl || ""),
      duration: Math.round((Number(song.duration || song.dt) || 0) / 1000),
      interval: __durationLabel(Math.round((Number(song.duration || song.dt) || 0) / 1000))
    };
  });
}
function __chartTX(page) {
  var begin = (page - 1) * 30;
  var url = "https://c.y.qq.com/v8/fcg-bin/fcg_v8_toplist_cp.fcg?tpl=3&page=detail&date=&topid=26&type=top" +
    "&song_begin=" + begin + "&song_num=30&g_tk=5381&loginUin=0&hostUin=0&format=json&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0";
  var data = __fetchJSON(url, { headers: { Referer: "https://y.qq.com/" } });
  var list = data.songlist || [];
  return list.map(function (entry) {
    var song = entry.data || entry;
    var singers = (song.singer || []).map(function (s) { return s.name; }).join("/");
    return {
      name: __str(song.songname || song.name), singer: singers, source: "tx",
      songmid: __str(song.songmid || song.mid), id: __str(song.songid || song.id || ""),
      strMediaMid: __str(song.strMediaMid || ""), mediaMid: __str(song.strMediaMid || ""),
      albumName: __str(song.albumname || ""), albumId: __str(song.albummid || ""),
      cover: song.albummid ? "https://y.gtimg.cn/music/photo_new/T002R300x300M000" + song.albummid + ".jpg" : "",
      duration: Number(song.interval) || 0, interval: __durationLabel(song.interval)
    };
  });
}
function __chartKW(page) {
  var url = "http://kbangserver.kuwo.cn/ksong.s?from=pc&fmt=json&pn=" + (page - 1) +
    "&rn=30&type=bang&data=content&id=16&show_copyright_off=0&pcmp4=1&isbang=1";
  var data = __fetchJSON(url);
  var list = data.musiclist || [];
  return list.map(function (song) {
    var rid = __str(song.id || "");
    return {
      name: __str(song.name), singer: __str(song.artist), source: "kw",
      songmid: rid, id: rid, rid: rid, musicrid: "MUSIC_" + rid,
      albumName: __str(song.album), albumId: __str(song.albumid || ""),
      cover: __str(song.pic || ""), duration: Number(song.duration) || 0,
      interval: __durationLabel(song.duration)
    };
  });
}
function __chartKG(page) {
  var url = "https://mobilecdnbj.kugou.com/api/v3/rank/song?version=9108&ranktype=1&plat=0&pagesize=30" +
    "&area_code=1&page=" + page + "&volid=0&rankid=8888&with_res_tag=1";
  var data = __fetchJSON(url);
  var list = (data.data && data.data.info) || [];
  return list.map(function (song) {
    var img = __str(song.imgurl || song.album_img || "").replace("{size}", "300");
    return {
      name: __str(song.songname || song.filename).replace(/<[^>]+>/g, ""),
      singer: __str(song.singername || song.author_name), source: "kg",
      songmid: __str(song.hash), id: __str(song.hash), hash: __str(song.hash),
      albumName: __str(song.album_name), albumId: __str(song.album_id || ""),
      cover: img, duration: Number(song.duration) || 0,
      interval: __durationLabel(song.duration)
    };
  });
}
var __charts = { tx: __chartTX, wy: __chartWY, kw: __chartKW, kg: __chartKG };

// ---- 平台歌词（源未声明 lyric 动作时宿主补齐） ----
function __lyricPlatform(info) {
  try {
    if (info.source === "wy") {
      var wy = __fetchJSON("https://music.163.com/api/song/lyric?id=" + encodeURIComponent(info.songmid) + "&lv=1&kv=1&tv=-1",
        { headers: { Referer: "https://music.163.com/" } });
      return __str(wy.lrc && wy.lrc.lyric);
    }
    if (info.source === "tx") {
      var tx = __fetchJSON("https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg?songmid=" +
        encodeURIComponent(info.songmid) + "&format=json&nobase64=1&g_tk=5381&loginUin=0&hostUin=0&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0",
        { headers: { Referer: "https://y.qq.com/portal/player.html" } });
      return __str(tx.lyric);
    }
    if (info.source === "kw") {
      var kw = __fetchJSON("http://m.kuwo.cn/newh5/singles/songinfoandlrc?musicId=" + encodeURIComponent(info.songmid));
      var rows = (kw.data && kw.data.lrclist) || [];
      return rows.map(function (row) {
        var time = Number(row.time) || 0;
        var m = Math.floor(time / 60);
        var s = time - m * 60;
        var ss = s < 10 ? "0" + s.toFixed(2) : s.toFixed(2);
        return "[" + (m < 10 ? "0" : "") + m + ":" + ss + "]" + __str(row.lineLyric);
      }).join("\n");
    }
    if (info.source === "kg") {
      var search = __fetchJSON("https://lyrics.kugou.com/search?ver=1&man=yes&client=mobi&keyword=" +
        encodeURIComponent((info.name || "") + " " + (info.singer || "")) +
        "&duration=" + ((Number(info.duration) || 0) * 1000) + "&hash=" + encodeURIComponent(info.hash || info.songmid));
      var candidates = search.candidates || [];
      if (!candidates.length) return "";
      var got = __fetchJSON("https://lyrics.kugou.com/download?ver=1&client=mobi&id=" +
        encodeURIComponent(candidates[0].id) + "&accesskey=" + encodeURIComponent(candidates[0].accesskey) + "&fmt=lrc&charset=utf8");
      if (got.content) return host.utf8Decode(host.base64Decode(__str(got.content)));
      return "";
    }
    if (info.source === "mg") {
      var mg = __fetchJSON("https://music.migu.cn/v3/api/music/audioPlayer/getLyric?copyrightId=" +
        encodeURIComponent(info.copyrightId || info.songmid),
        { headers: { Referer: "https://music.migu.cn/" } });
      return __str(mg.lyric || (mg.data && mg.data.lyric));
    }
  } catch (e) {
    return "";
  }
  return "";
}

// ---- guo 模块导出 ----
function __qualityOrder(qualitys) {
  var rank = { "320k": 0, "flac": 1, "flac24bit": 2, "128k": 3 };
  return qualitys.slice().sort(function (a, b) {
    var ra = rank[a] === undefined ? 4 : rank[a];
    var rb = rank[b] === undefined ? 4 : rank[b];
    return ra - rb;
  });
}
module.exports = {
  validCategory: function (category) {
    if (!category) return true;
    return __platforms().indexOf(category) >= 0;
  },
  categories: function () {
    return __platforms().map(function (platform) {
      return { id: platform, name: __platformNames[platform] || platform };
    });
  },
  catalogPage: function (page, category) {
    page = Number(page) || 1;
    var platform = category || __platforms()[0];
    var chart = __charts[platform];
    var infos = [];
    if (chart) {
      try { infos = chart(page) || []; } catch (e) { infos = []; }
    }
    if (!infos.length && page === 1 && __searchers[platform]) {
      // 榜单接口失效时用热门搜索兜底，分类页不至于空白。
      try { infos = __searchers[platform](1, "热门") || []; } catch (e) { infos = []; }
    }
    return {
      items: infos.filter(function (info) { return info.songmid || info.hash || info.copyrightId; }).map(__songDrama),
      hasMore: infos.length >= 30
    };
  },
  search: function (page, query) {
    page = Number(page) || 1;
    query = __trim(query);
    if (!query) return { items: [], hasMore: false };
    var buckets = [];
    var errors = [];
    __platforms().forEach(function (platform) {
      var searcher = __searchers[platform];
      if (!searcher) return;
      try {
        buckets.push(searcher(page, query) || []);
      } catch (e) {
        errors.push((__platformNames[platform] || platform) + "：" + __str(e && e.message || e));
        buckets.push([]);
      }
    });
    // 五平台结果轮流排，避免单平台占满前排。
    var infos = [];
    for (var i = 0; i < 30; i++) {
      for (var b = 0; b < buckets.length; b++) {
        if (buckets[b][i]) infos.push(buckets[b][i]);
      }
    }
    var out = {
      items: infos.filter(function (info) { return info.songmid || info.hash || info.copyrightId; }).map(__songDrama),
      hasMore: buckets.some(function (bucket) { return bucket.length >= 30; })
    };
    if (!out.items.length && errors.length) out.warning = errors.join("；");
    return out;
  },
  detail: function (sourceId) {
    __ensureLX();
    var info = __decodeInfo(sourceId);
    var drama = __songDrama(info);
    var lyric = "";
    if (__actions(info.source).indexOf("lyric") >= 0) {
      // 源声明了 lyric 动作（local 或自带）：走源，失败再平台兜底。
      // handler 返回 Promise，detail 本身也返回 Promise 由 invoker 轮询。
      return Promise.resolve(__lxHandler({ source: info.source, action: "lyric", info: { musicInfo: info } }))
        .then(function (result) {
          lyric = __str(__isObject(result) ? result.lyric : result);
          if (!lyric) lyric = __lyricPlatform(info);
          return __detailResult(info, drama, lyric);
        }, function () {
          return __detailResult(info, drama, __lyricPlatform(info));
        });
    }
    lyric = __lyricPlatform(info);
    return __detailResult(info, drama, lyric);
  },
  resolveMedia: function (task) {
    __ensureLX();
    var chapter = (task && task.chapter) || {};
    var id = __str(chapter.id);
    var marker = id.lastIndexOf(":%7B");
    if (marker < 0) throw new Error("分集缺少播放标识，请刷新详情后重试");
    var payload = JSON.parse(decodeURIComponent(id.slice(marker + 1)));
    var info = payload.info;
    var quality = payload.q || "320k";
    return Promise.resolve(__lxHandler({
      source: info.source,
      action: "musicUrl",
      info: { type: quality, musicInfo: info }
    })).then(function (result) {
      var url = __trim(__isObject(result) ? result.url : result);
      if (!/^https?:\/\//i.test(url)) {
        throw new Error("落雪源未返回播放地址（" + (__platformNames[info.source] || info.source) + " " + quality + "）");
      }
      __ensureHost(url);
      return { url: url, name: (__platformNames[info.source] || info.source) + " " + quality };
    });
  }
};
function __detailResult(info, drama, lyric) {
  var qualitys = __qualityOrder(__qualitys(info.source));
  var lines = qualitys.map(function (quality) {
    var key = encodeURIComponent(JSON.stringify({ q: quality, info: info }));
    var chapter = {
      id: host.chapterId(drama.sourceId, key),
      source: host.source,
      title: info.name || "未命名",
      currentEpisode: 1,
      mediaType: "audio",
      contentKind: "audio"
    };
    if (lyric) chapter.lyric = lyric;
    return { name: quality, chapters: [chapter] };
  });
  drama.totalEpisode = 1;
  var detail = { drama: drama, chapters: lines.length ? lines[0].chapters : [] };
  if (lines.length > 1) detail.lines = lines;
  return detail;
}
`
