# TVBox JAR 爬虫支持（仅安卓）

1.1.24 起，安卓版可安装并运行 TVBox 配置里的 JAR 爬虫站点
（`type: 3`、`api: "csp_Xxx"`）。iOS/Mac 没有 Java/ART，
导入时这类站点仍逐项标注「仅安卓版支持」跳过；安卓装好的
JAR 模块经备份迁到 iOS/Mac 时，打开会明确报错，模块可卸载。

## 链路

- 导入：`native/core/source_convert.go` 分类站点，jar 地址取
  站点 `jar` 字段、其次配置顶层 `spider`（形态
  `地址;md5;校验值`，相对地址按配置地址补全，只收公网
  http(s)）。站点转换成普通 guo JS 模块（manifest
  `convertedFrom: "tvbox"`，id 为 `jar` + 12 位哈希），JS 层
  只做 TVBox dict → guo 接口映射，与 PY 源同构。
- 执行：JS 经 `host.jarCall` 调 Go 宿主
  （`native/core/module_jar_source.go` 校验方法/地址/超时
  55 秒），安卓上经 JNI 回调 Kotlin `JarSpiderBridge`
  （`android/app/src/main/kotlin/com/guoapp/JarSpiderBridge.kt`）：
  jar 下载到 `filesDir/jar-spiders/` 缓存（配置声明 md5 时
  校验，不符丢弃重下，上限 64MB），文件置只读后
  `DexClassLoader` 加载，反射实例化
  `com.github.catvod.spider.<类名>`，`init(Context, extend)`
  后按方法反射调用 `homeContent` / `homeVideoContent` /
  `categoryContent` / `detailContent` / `searchContent` /
  `playerContent`。Spider 实例按模块缓存，保留 init 状态；
  同一实例调用串行。
- 注册：Go 核心 .so 由 Dart FFI 打开，JNI_OnLoad 不触发，
  所以 `MainActivity.onCreate` 里 `JarSpiderBridge.register`
  主动 `System.loadLibrary("duanju_core")` 并把回调对象注册
  进 Go（`module_jar_runtime_android.go` 的
  `Java_com_guoapp_JarSpiderBridge_nativeRegister`）。

## 分类

TVBox 配置导入的源（CMS/JS/PY/JAR）manifest 带
`convertedFrom: "tvbox"`，点播切换源面板与模块已安装分类
都有 TVBOX 类收它们；旧版导入的没有标记，仍按 id 前缀分
（cms/js-py），重新导入后进 TVBOX。模块页标签统一大写
TVBOX / IPTV。

## 已知限制

- 爬虫依赖 TVBox 应用本体类（如 `com.github.tvbox.osc.*`）
  时加载失败，报错会说明缺少依赖类；自带 okhttp/gson/jsoup
  的标准 catvod spider jar 可直接跑。
- `playerContent` 返回 `proxy://127.0.0.1:9978/...` 本地
  代理地址或 `parse=1` 解析页时不支持（与 PY 源同限，
  localProxy 转调未接 JAR）。
- 爬虫卡死无法强杀：调用 55 秒先超时报错，实例锁可能仍被
  占，后续该源调用排队，重启应用恢复。
- jar 是任意代码执行，与 JS/PY 源同级：只导入自己信任的
  配置。
