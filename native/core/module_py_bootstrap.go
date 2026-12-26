package core

import (
	"encoding/base64"
	"strconv"
	"strings"
)

// pyBootstrapCore 是各平台共用的 Python 引导代码：安装
// requests / base.spider 垫片，exec 源代码并实例化 Spider，
// _handle_json 按 JSON 请求分发并回 JSON。桌面子进程在 core
// 后追加 stdin 按行协议（pyBootstrap），iOS/Android 内嵌解释器
// 直接调用 _handle_json（module_py_runtime_ios.go /
// module_py_runtime_android.go）。
//
// 垫片语义参考映果插件（gnoix-guoapp-plugin）PythonSource.swift
// 的引导代码，区别是网络直接用标准库 urllib（不经宿主 HTTP
// 层，因此不受 manifest.hosts 白名单约束，见 docs/py-source.md
// 安全说明），且真实安装的 requests 若存在也不用——统一垫片
// 保证各端行为一致、零三方依赖。
//
// 请求 JSON：
//
//	{"key": "源标识", "code": "<base64>", "extend": "",
//	 "method": "...", "args": [...]}
//
// code 只在该 key 尚未加载时执行（桌面子进程每源一进程，
// 首个请求带 code；内嵌解释器多源共存，靠 key 区分 Spider
// 实例，重复带 code 不重载、保留 init 状态）。
// 响应 JSON：{"ok": true, "result": {...}} 或
// {"ok": false, "error": "..."}。源代码的 print 被重定向到
// stderr，不污染协议。
const pyBootstrapCore = `
import sys, os, json, base64, traceback, inspect

sys.stdout = sys.stderr

def _install_shims():
    import types, ssl, gzip as _gzip
    import urllib.request, urllib.parse, urllib.error
    import http.cookiejar

    try:
        _ctx = ssl.create_default_context()
    except Exception:
        # Android Chaquopy OpenSSL 无默认 CA 路径时
        # create_default_context 可能抛错；垫片本来就关校验，
        # 退到裸上下文即可，不能让它拖垮整个引导。
        _ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    _ctx.check_hostname = False
    _ctx.verify_mode = ssl.CERT_NONE

    class _Resp:
        def __init__(self, status, headers, body, url):
            self.status_code = status
            self.headers = headers or {}
            self.content = body or b""
            self.url = url or ""
            self.encoding = None
            self.cookies = {}
            self.history = []
        @property
        def text(self):
            enc = self.encoding
            if not enc:
                ctype = ""
                for k, v in self.headers.items():
                    if k.lower() == "content-type":
                        ctype = v
                        break
                if "charset=" in ctype:
                    enc = ctype.split("charset=")[-1].split(";")[0].strip()
            enc = enc or "utf-8"
            try:
                return self.content.decode(enc)
            except Exception:
                return self.content.decode("utf-8", "replace")
        def json(self):
            return json.loads(self.text)
        def raise_for_status(self):
            if self.status_code >= 400:
                raise Exception("HTTP %d" % self.status_code)
        @property
        def ok(self):
            return self.status_code < 400
        def iter_content(self, chunk_size=8192):
            for i in range(0, len(self.content), chunk_size):
                yield self.content[i:i + chunk_size]
        def close(self):
            pass
        def __enter__(self):
            return self
        def __exit__(self, *a):
            return False

    class _NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, req, fp, code, msg, headers, newurl):
            return None

    def _do_request(session, method, url, headers=None, data=None,
                    json_body=None, params=None, timeout=30, cookies=None,
                    allow_redirects=True, auth=None, files=None, **kw):
        if params:
            qs = urllib.parse.urlencode(params, doseq=True)
            url = url + ("&" if "?" in url else "?") + qs
        hdrs = {}
        if session is not None:
            hdrs.update(session.headers)
        hdrs.update(headers or {})
        body = None
        if files:
            boundary = "----yingguoPyBoundary7MA4YWxk"
            parts = []
            fields = data if isinstance(data, dict) else {}
            for k, v in fields.items():
                parts.append(("--" + boundary + "\r\n"
                    'Content-Disposition: form-data; name="%s"\r\n\r\n%s\r\n'
                    % (k, v)).encode("utf-8"))
            for k, v in files.items():
                if isinstance(v, (list, tuple)):
                    fname = v[0]
                    content = v[1] if len(v) > 1 else b""
                else:
                    fname, content = k, v
                if isinstance(content, str):
                    content = content.encode("utf-8")
                parts.append(("--" + boundary + "\r\n"
                    'Content-Disposition: form-data; name="%s"; filename="%s"\r\n'
                    "Content-Type: application/octet-stream\r\n\r\n"
                    % (k, fname)).encode("utf-8") + content + b"\r\n")
            parts.append(("--" + boundary + "--\r\n").encode("utf-8"))
            body = b"".join(parts)
            hdrs.setdefault("Content-Type",
                            "multipart/form-data; boundary=" + boundary)
        elif json_body is not None:
            body = json.dumps(json_body).encode("utf-8")
            hdrs.setdefault("Content-Type", "application/json")
        elif data is not None:
            if isinstance(data, dict):
                body = urllib.parse.urlencode(data, doseq=True).encode("utf-8")
                hdrs.setdefault("Content-Type",
                                "application/x-www-form-urlencoded")
            elif isinstance(data, str):
                body = data.encode("utf-8")
            else:
                body = bytes(data)
        if auth:
            token = base64.b64encode(
                ("%s:%s" % (auth[0], auth[1])).encode("utf-8")).decode()
            hdrs.setdefault("Authorization", "Basic " + token)
        cookie_parts = []
        if session is not None and session.cookies:
            cookie_parts += ["%s=%s" % kv for kv in session.cookies.items()]
        if isinstance(cookies, dict):
            cookie_parts += ["%s=%s" % kv for kv in cookies.items()]
        elif isinstance(cookies, str) and cookies:
            cookie_parts.append(cookies)
        if cookie_parts and not any(k.lower() == "cookie" for k in hdrs):
            hdrs["Cookie"] = "; ".join(cookie_parts)
        if isinstance(timeout, (list, tuple)):
            timeout = timeout[-1] if timeout else 30
        req = urllib.request.Request(str(url), data=body, headers=hdrs,
                                     method=method.upper())
        handlers = [urllib.request.HTTPSHandler(context=_ctx)]
        if session is not None:
            handlers.append(urllib.request.HTTPCookieProcessor(session._jar))
        if not allow_redirects:
            handlers.append(_NoRedirect())
        opener = urllib.request.build_opener(*handlers)
        try:
            with opener.open(req, timeout=float(timeout or 30)) as resp:
                raw = resp.read()
                status, rheaders, final = resp.status, dict(resp.headers), resp.geturl()
        except urllib.error.HTTPError as e:
            raw = e.read()
            status, rheaders, final = e.code, dict(e.headers or {}), e.geturl()
        if (rheaders.get("Content-Encoding") or "").lower() == "gzip" and raw:
            try:
                raw = _gzip.decompress(raw)
            except Exception:
                pass
        return _Resp(status, rheaders, raw, final)

    _requests = types.ModuleType("requests")

    class _Session:
        def __init__(self):
            self.headers = {}
            self.cookies = {}
            self.verify = True
            self.proxies = {}
            self._jar = http.cookiejar.CookieJar()
        def request(self, method, url, **kw):
            if "json" in kw:
                kw["json_body"] = kw.pop("json")
            return _do_request(self, method, url, **kw)
        def get(self, url, **kw):
            return self.request("GET", url, **kw)
        def post(self, url, **kw):
            return self.request("POST", url, **kw)
        def head(self, url, **kw):
            return self.request("HEAD", url, **kw)
        def put(self, url, **kw):
            return self.request("PUT", url, **kw)
        def delete(self, url, **kw):
            return self.request("DELETE", url, **kw)
        def close(self):
            pass
        def __enter__(self):
            return self
        def __exit__(self, *a):
            return False

    _default_session = _Session()

    def _top(method):
        def call(url, **kw):
            if "json" in kw:
                kw["json_body"] = kw.pop("json")
            return _do_request(_default_session, method, url, **kw)
        return call

    _requests.Session = _Session
    _requests.Response = _Resp
    _requests.get = _top("GET")
    _requests.post = _top("POST")
    _requests.head = _top("HEAD")
    _requests.put = _top("PUT")
    _requests.delete = _top("DELETE")
    _requests.request = lambda method, url, **kw: _top(method)(url, **kw)
    _exc = types.ModuleType("requests.exceptions")
    for _n in ("RequestException", "ConnectionError", "Timeout",
               "ConnectTimeout", "ReadTimeout", "HTTPError",
               "TooManyRedirects", "InvalidURL"):
        setattr(_exc, _n, type(_n, (Exception,), {}))
    _requests.exceptions = _exc
    _pkg = types.ModuleType("requests.packages")
    _urllib3 = types.ModuleType("requests.packages.urllib3")
    _urllib3.disable_warnings = lambda *a, **k: None
    _pkg.urllib3 = _urllib3
    _requests.packages = _pkg
    sys.modules.setdefault("requests", _requests)
    sys.modules.setdefault("requests.exceptions", _exc)
    sys.modules.setdefault("requests.packages", _pkg)
    sys.modules.setdefault("requests.packages.urllib3", _urllib3)
    # 若环境里真装了 requests，上面 setdefault 不会覆盖垫片：
    # 垫片在 exec 源代码前先注册，保证行为确定。
    sys.modules["requests"] = _requests
    sys.modules["requests.exceptions"] = _exc
    sys.modules["requests.packages"] = _pkg
    sys.modules["requests.packages.urllib3"] = _urllib3

    # ---- base.spider 垫片（TVBox 惯例基类）----
    _base = types.ModuleType("base")
    _spider_mod = types.ModuleType("base.spider")

    class _BaseSpider:
        def getName(self):
            return ""
        def init(self, extend=""):
            pass
        def homeContent(self, filter=False):
            return {}
        def homeVideoContent(self):
            return {}
        def categoryContent(self, tid, pg, filter=False, extend=None):
            return {}
        def detailContent(self, ids):
            return {}
        def searchContent(self, key, quick, pg="1"):
            return {}
        def playerContent(self, flag, id, vipFlags=None):
            return {"parse": 0, "url": id}
        def localProxy(self, params):
            return None
        def isVideoFormat(self, url):
            return False
        def manualVideoCheck(self):
            return False
        def destroy(self):
            pass
        def fetch(self, url, headers=None, timeout=30, **kw):
            return _do_request(_default_session, "GET", url,
                               headers=headers, timeout=timeout, **kw)
        def post(self, url, data=None, headers=None, timeout=30, **kw):
            if "json" in kw:
                kw["json_body"] = kw.pop("json")
            return _do_request(_default_session, "POST", url, headers=headers,
                               data=data, timeout=timeout, **kw)
        def getProxyUrl(self, local=False):
            # TVBox 惯例形态。宿主不监听 9978，而是识别这个
            # 形态的播放地址并改写到本机随机端口的代理服务
            # （module_py_localproxy.go），源拼 &url=... 即可。
            return "http://127.0.0.1:9978/proxy?do=py"
        def log(self, msg):
            print(msg, file=sys.stderr)

    _spider_mod.Spider = _BaseSpider
    _base.spider = _spider_mod
    sys.modules["base"] = _base
    sys.modules["base.spider"] = _spider_mod

_install_shims()

# key -> Spider 实例。桌面每源一进程只用默认 key；内嵌解释器
# 多源共存，key 含模块 id + 代码/extend 摘要（宿主生成）。
_spiders = {}

def _trim_args(fn, args):
    try:
        params = list(inspect.signature(fn).parameters.values())
    except (TypeError, ValueError):
        return args
    if any(p.kind == inspect.Parameter.VAR_POSITIONAL for p in params):
        return args
    count = sum(1 for p in params
                if p.kind in (inspect.Parameter.POSITIONAL_ONLY,
                              inspect.Parameter.POSITIONAL_OR_KEYWORD))
    return args[:count]

def _load(code_b64, extend):
    raw = base64.b64decode(code_b64)
    try:
        text = raw.decode("utf-8-sig")
    except UnicodeDecodeError:
        text = raw.decode("gbk", "replace")
    namespace = {"__name__": "__py_source__", "__file__": "<py-source>"}
    exec(compile(text, "<py-source>", "exec"), namespace)
    cls = namespace.get("Spider")
    if not inspect.isclass(cls):
        for value in namespace.values():
            if inspect.isclass(value) and hasattr(value, "homeContent"):
                cls = value
                break
    if not inspect.isclass(cls):
        raise Exception("源里没有找到 Spider 类")
    spider = cls()
    init = getattr(spider, "init", None)
    if callable(init):
        init(*_trim_args(init, [extend or ""]))
    return spider

def _json_default(obj):
    if isinstance(obj, (bytes, bytearray)):
        return bytes(obj).decode("utf-8", "replace")
    return str(obj)

def _normalize_local_proxy(result):
    # TVBox localProxy 返回 [code, mime, body, headers] 四元组
    # （body 可 str/bytes，headers 可 dict/None），也有源返回
    # 三元组或 dict。归一化成 dict，body 走 base64，避免二进制
    # 分片被 JSON 的 utf-8 替换损坏。
    code, mime, body, headers = 200, "", b"", {}
    if result is None:
        code = 404
    elif isinstance(result, dict):
        code = result.get("code") or result.get("status") or 200
        mime = (result.get("mime") or result.get("content-type")
                or result.get("contentType") or result.get("type") or "")
        body = result.get("body")
        if body is None:
            body = result.get("content")
        if body is None:
            body = result.get("data") or b""
        headers = result.get("headers") or result.get("header") or {}
    elif isinstance(result, (list, tuple)):
        if len(result) > 0 and result[0] is not None:
            code = result[0]
        if len(result) > 1 and result[1]:
            mime = result[1]
        if len(result) > 2 and result[2] is not None:
            body = result[2]
        if len(result) > 3 and result[3]:
            headers = result[3]
    elif isinstance(result, (str, bytes, bytearray)):
        body = result
    if isinstance(body, str):
        body = body.encode("utf-8")
    elif isinstance(body, bytearray):
        body = bytes(body)
    elif not isinstance(body, bytes):
        body = str(body).encode("utf-8")
    if isinstance(headers, (list, tuple)):
        headers = {str(k): str(v) for k, v in headers}
    elif isinstance(headers, dict):
        headers = {str(k): str(v) for k, v in headers.items()
                   if v is not None}
    else:
        headers = {}
    try:
        code = int(code)
    except Exception:
        code = 200
    return {"code": code, "mime": str(mime or ""),
            "bodyB64": base64.b64encode(body).decode(),
            "headers": headers}

def _handle(request):
    key = request.get("key") or "__default__"
    if request.get("code") and key not in _spiders:
        _spiders[key] = _load(request["code"], request.get("extend") or "")
    spider = _spiders.get(key)
    if spider is None:
        raise Exception("PY 源尚未加载")
    method = request.get("method") or ""
    fn = getattr(spider, method, None)
    if not callable(fn):
        raise Exception("源未实现 %s" % method)
    args = _trim_args(fn, list(request.get("args") or []))
    result = fn(*args)
    if method == "localProxy":
        return _normalize_local_proxy(result)
    if result is None:
        result = {}
    return result

def _handle_json(line):
    try:
        _payload = {"ok": True, "result": _handle(json.loads(line))}
    except Exception:
        _trace = traceback.format_exc(limit=6)
        _payload = {"ok": False, "error": _trace[-2000:]}
    try:
        return json.dumps(_payload, ensure_ascii=False,
                          default=_json_default)
    except Exception:
        return json.dumps(
            {"ok": False, "error": "PY 源返回值无法序列化"},
            ensure_ascii=False)
`

// pyBootstrap 是桌面子进程的完整引导：core 后追加 stdin 按行
// 协议，响应写回原 stdout 的 dup fd（core 已把 sys.stdout
// 重定向到 stderr，源的 print 不污染协议）。
const pyBootstrap = pyBootstrapCore + `
_proto = os.fdopen(os.dup(1), "w", encoding="utf-8", buffering=1)
for _line in sys.stdin:
    _line = _line.strip()
    if not _line:
        continue
    _proto.write(_handle_json(_line) + "\n")
    _proto.flush()
`

// pyEmbeddedBootstrapScript 把 pyBootstrapCore 以 base64 嵌入引导
// 脚本执行，失败 traceback 写进 __yingguo_boot_error 供 C 层读出。
// iOS/Android 内嵌解释器共用。
func pyEmbeddedBootstrapScript() string {
	encoded := base64.StdEncoding.EncodeToString([]byte(pyBootstrapCore))
	var chunks strings.Builder
	for len(encoded) > 0 {
		part := encoded[:min(len(encoded), 120)]
		encoded = encoded[len(part):]
		chunks.WriteString(strconv.Quote(part))
		chunks.WriteString("\n")
	}
	return "import base64 as __yingguo_b64, traceback as __yingguo_tb\n" +
		"__yingguo_boot_error = \"\"\n" +
		"__yingguo_request = \"\"\n" +
		"__yingguo_response = \"\"\n" +
		"try:\n" +
		"    exec(compile(__yingguo_b64.b64decode(\n" +
		chunks.String() +
		"    ).decode(\"utf-8\"), \"<yingguo-py-bootstrap>\", \"exec\"), globals())\n" +
		"except BaseException:\n" +
		// 只保留尾部：C 层错误缓冲有限，异常类型/消息在
		// traceback 最后一行，截断头部不能截掉它。
		"    __yingguo_boot_error = __yingguo_tb.format_exc(limit=8)[-1500:]\n" +
		"    raise\n"
}
