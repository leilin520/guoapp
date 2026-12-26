# PY 源（TVBox Python / base.spider）支持

当前状态：**识别 + 转换 + 桌面真跑 + iOS 内嵌 CPython 3.13 + Android 内嵌 CPython 3.11（三 ABI，待 CI + 真机验证）+ localProxy 本地代理（解密 m3u8 类源）。**

## 方案评估

| 方案 | 结论 |
| --- | --- |
| A. 转成 guo JS 模块，在 JS 里实现 Python 子集解释器 | 不现实。真实 PY 源用类、装饰器、生成器、正则、hashlib、threading、第三方库，子集解释器维护成本远超内嵌 CPython，且必然在长尾源上静默出错。 |
| B. Go 核心 cgo 内嵌 CPython（三端打包 BeeWare/Chaquopy） | 正道，但工作量大：每端一套打包、签名、体积与 CI 改动，且 Go↔CPython 桥（GIL、线程、回调）要单独验证。接入步骤见下文，作为第二阶段。 |
| C. 安装时识别并生成模块，运行时执行 | **首版采用。** 生成普通 guo JS 模块（原始 PY 代码 base64 随模块保存，JS 只做字段映射），执行经 `host.pyCall` 交给宿主运行时：桌面用系统 Python 3 子进程真跑；iOS 内嵌 BeeWare CPython、Android 内嵌 Chaquopy 预编译 CPython（见下）。 |

## 首版已实现

代码都在 `native/core/` 新增文件，未改既有文件：

- `module_py_source.go`
  - 转换入口（供 `module_install.go` 调用）：
    ```go
    func convertPythonSource(raw []byte) (manifest, code []byte, ok bool, err error)
    func convertPythonSourceExt(raw []byte, extend string) (manifest, code []byte, ok bool, err error)
    ```
    `ok=false` = 不是 PY 源，继续原有 zip/JS/CMS 路径；`ok=true, err!=nil`
    = 确认是 PY 源但转换失败（如超 2.5MB、import 了 `base.spider`
    却没有 `class Spider`），把 `err` 直接报给用户。`ok=true, err=nil`
    时 `manifest/code` 可直接走 `parseModule` + `writeModuleLocked`。
    `extend` 是 TVBox 订阅配置给源的初始化参数，运行时传给
    `Spider.init(extend)`；没有就用无 Ext 版本。
  - 识别：`class Spider(...)` + TVBox 方法（homeContent /
    categoryContent / detailContent / searchContent / playerContent
    等），或 import `base.spider`。JSON/JS/zip/普通文本不误判。
  - 元数据静态提取（安装预览不执行源代码）：名称取 `getName()`
    字面量返回，其次 `name = "..."`，都没有用摘要占位名；
    id 为 `py` + 代码 SHA256 前 12 位（同代码重装覆盖同一模块）；
    `hosts` 静态提取代码里的 http(s) 主机名（上限 32）；
    manifest 另带 `convertedFrom: "tvbox-python"` 与 `pySha256`。
  - 生成的 `main.js` 实现 `validCategory/categories/catalogPage/
    search/detail/resolveMedia`，把 TVBox dict 映射成 guo 接口：
    `class[]→分类`、`list[]→{items,hasMore}`（pagecount 判翻页）、
    `vod_play_from/vod_play_url`（`$$$`/`#`/`$`）→剧集；
    分类 `type_id` 含 `|`/`/` 时编码透传（guo 分类 id 不允许
    这些字符，真源如五平台的 `tx|movie`）；
    剧集标识里编码 `[flag, episodeId]`，`playerContent` 的
    `header` 提取 Referer/User-Agent/Cookie/Origin。
    `parse=1/jx=1` 且非直链时报「不支持 WebView 解析」。
- `module_py_bootstrap.go`：子进程内 Python 引导。`requests`
  垫片（urllib 实现 Session/cookies/重定向/multipart/异常类）+
  `base.spider` 垫片（fetch/post/getProxyUrl/log 等），语义参考
  映果插件 `PythonSource.swift`。每源独立命名空间 exec、Spider
  实例常驻；方法参数按签名裁剪（兼容 searchContent 少参等变体）；
  源的 `print` 重定向 stderr，不污染协议。
- `module_py_runtime_desktop.go`（darwin/linux/windows）：系统
  Python 3 子进程运行时。每源一个常驻进程（上限 8，空闲 10 分钟
  回收），stdin 按行 JSON 串行调用，单次超时 55 秒（模块调用
  上限 60 秒），超时/崩溃淘汰进程重建，源自身异常不杀进程。
  Python 查找：`YINGGUO_PYTHON` 环境变量优先；macOS 依次
  Homebrew、`/usr/local`、系统 python3（无 Xcode CLT 时
  `/usr/bin/python3` 是弹安装框的占位程序，确认 `xcode-select`
  可用才用）；Windows 依次 `py` 启动器、`python`、`python3`
  （Store 占位程序靠 `--version` 探测排除）；Linux 用 PATH 的
  `python3`。要求 ≥3.8，找不到时报明确错误并给安装指引。
- `module_py_runtime_ios.go`（ios）：内嵌 CPython。CI
  `scripts/build_ios.py` 下载 BeeWare
  `Python-3.13-iOS-support.b15.tar.gz`（sha256 校验，与映果
  插件同版本），把 `Python.framework` + 精简标准库嵌入
  Runner.app，lib-dynload `.so` 按 PEP 730 转
  `Frameworks/<name>.framework` + `.fwork` 占位；框架保持
  未签名，与整包一致，签名工具须递归签名嵌套 framework。
  Go 侧 cgo `dlopen`/`dlsym`（不静态链接，运行时缺失只影响
  PY 源）：`PYTHONHOME` 指向包内 `python/`，
  `Py_SetProgramName` 传可执行路径宽字符串（sys.executable
  定位 .fwork），`Py_Initialize` 后跑共用引导
  `pyBootstrapCore`，再 `PyEval_SaveThread` 释放 GIL；后续
  调用全局互斥串行 + `PyGILState_Ensure/Release`，多源靠
  key（模块+代码/extend 摘要）注册表隔离 Spider 实例。
  超时 55 秒报明确错误，但内嵌解释器无法强杀，卡死的源会
  阻塞后续 PY 调用，重启应用恢复。`--export-options` 签名
  导出路径暂不嵌入（嵌入须在签名之前），该包 PY 源不可用，
  未签名包自行递归签名可用。体积增量估计 10–15MB（未实测）。
- `module_py_runtime_android.go`（android）：内嵌 CPython。
  注意 `GOOS=android` 隐含 `linux` build tag，桌面子进程版
  的 tag 必须写 `(linux && !android)`，否则 Android 实际编
  的是桌面版（设备上找不到 python3，PY 源无法加载——此前
  APK 的实际状态），且与内嵌版重复定义 `pyRuntimeCall`。
  BeeWare Python-Android-support 已停在 3.10，改用 Chaquopy
  预编译包（Maven Central `com.chaquo.python:target`，
  `3.11.17-0`，sha256 校验；3.12+ 无 armeabi-v7a，三 ABI
  统一 3.11，与 iOS 3.13 并存）。CI
  `scripts/build_android.py` 下载支持包嵌入 APK：
  `jniLibs/<abi>/` 放 `libpython3.11.so` +
  `libssl/libcrypto/libsqlite3_python.so` + lib-dynload 扩展
  模块（扩展模块加 `lib` 前缀如 `lib_ssl.cpython-311.so`：
  Android 安装器只解压 `lib/<abi>/lib<name>.so` 形态条目到
  nativeLibraryDir，原名 `_ssl.cpython-311.so` 不落盘，
  `import ssl` 必失败——1.0.9 真机「Python 引导失败」根因；
  legacy packaging 已开。运行时在标准库 `lib-dynload` 建
  去前缀符号链接指向 nativeLibraryDir，找不到时兜底从 APK
  `lib/<abi>/` 条目解压扩展到 lib-dynload），
  `assets/python/stdlib.zip` 放精简标准库（540 文件）。
  Go 侧 cgo `dlopen`/`dlsym`（不静态链接，运行时缺失只影响
  PY 源）：nativeLibraryDir 经 `dladdr` 定位，OpenSSL/SQLite
  依赖按全路径预载；首个 PY 调用把标准库从 APK assets 解压
  到 `<数据目录>/python-runtime/3.11.17-0/lib/python3.11`
  （临时目录 + 原子改名 + 完成标记，旧版本目录清理），
  `PYTHONHOME` 指向解压根、`PYTHONPATH` 带标准库与
  nativeLibraryDir，`Py_Initialize` 后跑共用引导
  `pyBootstrapCore`，再 `PyEval_SaveThread` 释放 GIL；后续
  调用全局互斥串行 + `PyGILState_Ensure/Release`，多源靠
  key 注册表隔离。超时 55 秒报明确错误，内嵌解释器无法
  强杀，卡死的源阻塞后续 PY 调用，重启应用恢复。
  64 位 .so 已校验 16KB page 对齐（CI 脚本拦），
  Chaquopy 构建 API level 24 与 minSdk 24 一致。体积增量
  每 ABI APK 约 arm64-v8a/x86_64 19MB、armeabi-v7a 14MB
  （legacy packaging 下 .so 未压缩存 APK；split-per-abi
  分包不叠加）。`scripts/package_release.py` 校验 APK 内
  libpython/_ssl/标准库齐全。待 CI + 真机验证（见文末）。
- `module_py_runtime_stub.go`（其余平台）：直接返回
  「PY 运行时未内置」错误。

### 还差的接线（不在本批文件内）

`host.pyCall` 需要在 `module_host.go` 的 `hostUtilities` 里加
一行（生成 JS 已按此协议写好，未接线时自动降级为占位报错）：

```go
"pyCall": func(request string) (string, error) {
    return pyHostCall(instance.ctx, p.module.manifest.ID, request)
},
```

`module_install.go` 在拿到原始文件字节后、按 zip 解析之前调用
`convertPythonSource`（订阅导入若带 ext 用 `convertPythonSourceExt`），
`ok` 时走与 zip 模块相同的 parse/落盘/注册路径即可。安装确认
界面应提示：**PY 源是代码，以当前用户权限运行，只加可信来源**
（桌面子进程无沙箱；移动端内嵌后同理）。

### 首版限制（如实）

- Android/iOS 已内嵌（见上），均待真机验证；Android 为
  3.11、iOS 为 3.13，源若用 3.12+ 新语法会在 Android 报错。
- `localProxy` 已接（`module_py_localproxy.go`）：
  `getProxyUrl()` 返回 TVBox 惯例
  `http://127.0.0.1:9978/proxy?do=py`；`playerContent`
  返回该形态（或 `proxy://...`、源硬编码 9978）地址时，
  宿主登记随机 token 会话并改写为本机随机端口
  `/pyproxy/<token>.m3u8`，播放器请求时把 query 参数以
  dict 转调源 `localProxy(params)`，四元组
  `[code, mime, body, headers]` 归一化返回（body 走
  base64 通道，二进制分片不损坏）；返回列表内的代理地址
  再改写、相对分片按原列表地址解析。草莓视频（密文 m3u8
  AES 解密）即此形态，本地已验证解密列表可取。
- 分类筛选（filters）不透传：guo 分类接口无筛选参数，
  `categoryContent` 的 extend 传空 dict。
- 三方 C 扩展（lxml/Crypto/PIL 等）桌面靠用户自装
  （`pip install`），缺失时报错会点名库名；纯 Python +
  标准库 + requests 垫片的源可直接跑。
- `playerContent` 的自定义 header 只保留
  Referer/User-Agent/Cookie/Origin（guo 媒体凭据模型所限）。
- PY 代码上限 2.5MB（base64 后须装进 4MB 的 main.js）。

## 第二阶段：三端内嵌 CPython

目标形态：`pyRuntimeCall` 在移动端也真跑，协议与垫片不变
（`module_py_bootstrap.go` 的垫片/分发逻辑可原样搬进内嵌
解释器，桌面子进程与移动内嵌共用一份语义）。两条路线：

### 路线 1（推荐）：Go 核心 dlopen libpython

与映果插件 iOS 的做法一致（BeeWare Python-Apple-support 3.13，
插件 CI 已验证：下载 `Python-3.13-iOS-support` 包、嵌入
`Python.framework` + 精简标准库、运行时 dlopen + dlsym 调
C API，解释器缺失只影响 PY 源不拖垮本体）。搬到本仓：

- **iOS**：已按此路线落地（见上 `module_py_runtime_ios.go`
  与 `scripts/build_ios.py` 的 `embed_python_runtime`），
  待 CI + 真机验证。
- **macOS**：首版已可用系统 python3；要免依赖可同样嵌
  BeeWare macOS 切片（universal2），或继续子进程但打包一份
  python-build-standalone 到 .app 内、子进程指向它——后者
  改动最小、崩溃隔离最好，体积增量估计 15–25MB。macOS
  当前非沙箱（entitlements `app-sandbox=false`），子进程
  路线无额外障碍；若将来开沙箱需 `network.client` 等权限。
- **Android**：已按此路线落地（见上
  `module_py_runtime_android.go` 与 `scripts/build_android.py`
  的 `embed_python_runtime`），预编译包用 Chaquopy 而非
  BeeWare（其 Android 包停在 3.10；CPython 官方 PEP 738
  不发 Android 二进制）。待 CI + 真机验证。

桥接实现要点：解释器进程内单例、专用串行队列（GIL 下所有
调用排队，与桌面每源一进程不同，源之间共享解释器但独立
命名空间，参考插件 `__guo_load/__guo_invoke` 分发）；网络
仍走垫片 urllib（移动端无宿主 HTTP 注入时）或注入原生
`_guo_native.http` 复用核心的 TLS/代理；超时靠
`PyErr_SetInterrupt` 式异步异常或看门狗，无法强杀时标记
源不可用。工作量估计：iOS 1–2 天（含 CI 打包与真机验证），
Android 2–3 天（ABI/解压/对齐），桥接层共用约 1 天。

### 路线 2：Android Chaquopy Gradle 插件（Flutter 集成，未采用）

注：已落地的 Android 内嵌只借 Chaquopy 的预编译 CPython
二进制（target 包），不用其 Gradle 插件与 Java 桥，执行仍在
Go 核心 dlopen，与路线 1 一致。

`android/app/build.gradle.kts` 加 `com.chaquo.python` 插件，
`chaquopy { defaultConfig { version = "3.12"; pip { install("requests") } } }`，
Python 代码放 `android/app/src/main/python/`，Kotlin 侧
`Python.getInstance().getModule(...)` 调用。问题：guo 模块
调用链在 Go 核心里同步执行（goja），Go→Java 回调要经 JNI
全局引用在核心启动时注册，桥比路线 1 更绕；且 Chaquopy
与 Flutter Gradle 插件的版本兼容、ABI splits 配置都要
单独趟。体积增量每 ABI 估计 15–25MB（含 pip 包时更大）。
除非决定把 PY 执行整体搬到 Flutter 层，否则不推荐。

### 不做的事

- 不在 JS 里写 Python 解释器（方案 A）。
- 不把 PY 源转发到远程服务器执行（隐私与可用性都不行）。
- 内嵌后仍不承诺所有源可跑：C 扩展依赖、localProxy、
  WebView 解析（parse=1）是已知长尾，逐源处理。

## Android 真机验证点（CI 首包后）

1. 三个 ABI APK 分别安装启动，PY 源打开分类/搜索/详情/播放
   （至少一个纯标准库源 + 一个用 hashlib/ssl 的源）。
2. 首个 PY 调用标准库解压耗时与成功率；杀进程重开后复用
   解压目录（不重复解压）；覆盖升级后旧版本目录被清理。
3. 16KB page 设备（如 Pixel 新机）上 libpython 与扩展模块
   能加载（CI 已校验对齐，真机为准）。
4. armeabi-v7a 老设备 PY 源能跑（3.11 唯一覆盖 v7a 的版本）。
5. 卡死/超时源后其余功能不受影响，重启恢复；多 PY 源切换
   Spider 实例隔离。
6. APK 体积增量确认（arm64 约 +19MB）可接受。
