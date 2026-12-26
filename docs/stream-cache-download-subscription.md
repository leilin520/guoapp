# 播放分片缓存 / 下载续传重试 / 订阅 JS·PY 站点

三项都在 `native/core/`，不涉及前端协议变更（确认弹窗复用既有
`batch` / `batchSkipped` 字段）。

## 播放边播边缓存（`app_stream_cache.go`）

- HLS 分片与 `EXT-X-MAP` 初始化段经本地代理时落盘到
  `<cacheDir>/stream-cache/<会话 token>/`（无 cacheDir 时用系统
  临时目录），播放器请求分片时边下载边 tail 喂数据，不等整片
  下完；同一分片只下载一次，seek 回看/播放器重试读缓存，
  Range 请求直接从缓存文件切。
- 播放器请求某片时向前预取 6 片（并发 3，当前片不受预取并发
  限制）；直播列表追加新片且播放位置接近时续上预取。首片不
  在播放列表改写时预取，避免与既有 preload 抢带宽重复下载。
- 分片下载断线自动 Range 续传重试（共 3 次尝试，退避
  300ms/600ms，带 If-Range 校验，validator 变化则重下）。
- 单会话上限 512MB、单片上限 64MB，超限按最近最少使用淘汰
  已完成分片（保护当前播放位置前方预取窗口）。超大分片、
  实际是播放列表、写盘失败自动 bypass 回退原直连代理。
- 退出播放器/投屏结束/闲置过期/容量淘汰都走 `nativeCancel`，
  取消下载并删除整个会话缓存目录；进程被杀遗留的目录在下次
  启动流服务时清理（只删 1 小时前的）。
- 渐进式 MP4（`media` 资产）仍走原 Range 直连，不落盘缓存。

## 下载重试 + 断点续传（`app_download_retry.go`、`app_download_transfer.go`）

- 单文件（MP4/密钥）与 HLS 分片共用同一重试循环：总尝试
  6 次，退避 1s 起翻倍封顶 30s 加抖动，尊重 `Retry-After`
  （上限 60s）。
- 瞬时失败（连接断开、30 秒无数据、HTTP 408/429/5xx、body
  不完整）退避后从 `.part` 已落盘处 Range 续传；有
  ETag/Last-Modified 带 If-Range，无 validator 时靠续传总长
  一致校验（旧实现无 validator 直接从头下）。
- 服务器拒绝续传（416/412、validator/总长变化、范围不正确）
  清掉 `.part` 从头重下（限 2 次，不占重试次数）；服务器忽略
  Range 返回 200 则截断重写。
- 分片失败保留 `.part` + 元数据（旧实现直接删除），自动重试
  与用户点继续下载都能续传；分片完成即删元数据 `.json`。
  已下满但未改名（崩溃）时直接落盘完成，不再发请求。
- 确定性错误（4xx、内容类型不对、写盘失败、密钥格式错误）与
  用户暂停/取消不重试，立即上报。下载前抓播放列表重试 4 次
  （4xx 与非播放列表内容除外）。

## 订阅源 CMS/JS/PY（`source_convert.go`、`module_install.go`）

TVBox `sites` 逐个分类，顺序与订阅一致，确认弹窗逐条列出：

| 站点形态 | 处理 |
| --- | --- |
| type 0/1 CMS（或 api 含 `provide/vod`） | 直接转换安装（原有） |
| type 3，api 为 `.js` 文件 | 下载源文件，按现有 JS 转换（spider/DRpy js: 子集）安装，站点名优先，ext 透传给 `init(ext)` |
| type 3，api 为 `.py` 文件 | 下载源文件转 PY 模块，ext 透传给 `Spider.init(extend)` |
| drpy 形态：api 是引擎 `.js`/`csp_` 类，ext 是规则 `.js` 文件 | 下载 ext 规则文件转换 |
| type 3，api 无扩展名 http 地址 | 下载后按内容识别 JS/PY，识别不了标注原因 |
| `csp_*` JAR 爬虫、type 4 T4、本地/内网地址（TVBox 本地代理）、未知 type、缺 api | 不隐藏，进 `batchSkipped` 逐条写明原因 |
| JS/PY 下载失败/转换失败（如经典 DRpy 选择器规则） | 进 `batchSkipped` 写明站点名、类型与原因，不影响其他站点 |

- JS/PY 源文件下载并发 8、单站 30 秒超时、大小上限同模块包
  （8MB）；相对 api/ext 按订阅地址补全（裸 token/`csp_` 类名
  不误补）；重复站点（同接口/同文件同 ext）合并；单次可转换
  上限 300 个站点，跳过原因最多展示 100 条加汇总。
- 单个 TVBox 站点 JSON 对象、配置数组里的 type 3 条目同样
  支持；手动添加名称对 CMS/JS/PY 单源都生效。
- 同一 JS/PY 文件配不同 ext/站点名生成不同模块 ID；无 ext
  无覆盖名时 ID 与旧版一致，已装模块不受影响。
- 安全：站点地址指向本地/内网字面 IP 或 localhost 类主机名
  时直接跳过并标注，不下载；主机名解析到内网的情况与既有
  手动添加地址下载同级，未做 DNS 级拦截。
