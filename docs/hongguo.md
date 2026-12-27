# 内置红果短剧与在线仓库

## 内置红果

红果短剧是原生内置站源（id `hongguo`），从映果插件版移植。
自研链路优先，lvguo-core 只补官网拿不到的部分：

- 分类列表：红果官网 `hongguoduanju.com/category/{route}` 的 SSR
  数据（真人剧/漫剧/AI剧/漫画），无需签名。
- 详情：官网 SSR 与核心详情并行拉取后合并——元数据
  （标题/简介/总集数/封面）以官网为准，分集取更完整的
  一份（官网只有免费试看集，完整分集靠核心）。任一失败
  不影响另一份。
- 搜索、完整分集、取流：lvguo-core 经 C ABI 调用
  `search`/`detail`/`play`，播放地址是核心在 127.0.0.1 上提供的
  解密媒体流；核心同时启动本地 HTTP API（127.0.0.1:8780，
  被占用回退随机端口）。
- 核心不可用时搜索回退官网公开搜索接口，详情回退官网 SSR
  （只有免费试看集，标记 VIP），取流明确报错。
- 默认启用。模块源「已安装」里可停用/删除，停用后在「内置」
  区重新加入。

### 封面稳定化（进详情不闪）

同一张封面在各入口形态完全不同（2026-12-27 实测同一
series）：分类 SSR 是 `p3/p6-novel.byteimg.com/novel-pic/
<hash>~tplv-shrink:640:0.image`（无签名），详情 SSR 是
`p3-reading-sign.fqnovelpic.com/novel-pic/<hash>~tplv-...-
superreso-aifit:1200:0.image?lk3s=..&x-expires=..&
x-signature=..`（签名轮换），核心详情同理带签名。URL 一换，
Dart 稳定身份与 Go 封面缓存 key 全变，进详情必然重下
封面、先闪占位再淡入——这是「进详情封面闪」的根因，与
lvguo 本身无关。

根治（`hongguoCanonicalCover`）：`novel-pic/<hash>` 的
hash 是封面身份，所有入口（分类/搜索/详情/存量收藏经
`RepairCover`）统一重写为无签名稳定 URL
`https://p3-novel.byteimg.com/novel-pic/<hash>~tplv-shrink:960:0.image`
（实测 200），列表与详情同一 URL，缓存全程命中。配套：
Go `signedCoverHosts` 与 Dart `CoverLoader._signedHosts`
补 `fqnovelpic.com`；`cachedPaths` 改走 `coverKeyDigest`
（此前直接哈希原始 URL，签名封面同步缓存永不命中）；
Dart 稳定身份对 novel-pic 归一到 hash，存量签名封面与
新 URL 同一身份。

### 脱离 oilycn/lvguo 的评估（2026-12-27）

尚未脱离，不要误报。现状分工：

| 能力 | 链路 | 自研 |
| --- | --- | --- |
| 分类列表 | 官网 SSR | ✅ |
| 详情元数据/封面 | 官网 SSR（合并时为准） | ✅ |
| 搜索 | lvguo-core；官网接口兜底 | ❌ 官网搜索接口反爬拦截（实测 444 Access Denied），搜索页 SSR 只有空壳 |
| 完整分集 | lvguo-core；官网只有 3 集试看 | ❌ 完整 vid 列表要官方 App 接口 |
| 取流/下载 | lvguo-core 本地解密媒体流 | ❌ 要 App 接口签名（设备注册/请求签名/registerkey）+ CENC 媒体解密 |

完整脱离需要自研实现官方 App 接口的设备注册、请求签名
与媒体解密——这是 lvguo-core 的核心价值，协议未公开、
随官方风控变化，本轮无法可靠完成（硬写一个未验证的
签名实现只会让红果整体不可用）。本轮已把能自研的
最大化：分类、详情元数据、封面全自研，核心只剩搜索、
完整分集、取流三件事。后续若要继续脱离，顺序建议：
先攻搜索（官网接口在真机 Go 浏览器传输下是否仍 444
需真机验证；若通，搜索可先脱离），分集/取流最后。

### lvguo-core 构建与许可证

- lvguo-core（https://github.com/Amor5207/lvguo-core，GPL-3.0）：
  红果分集、取流、CENC 解密与本地媒体服务。
- CI 构建时 `scripts/build_lvguo.py` 从
  oilycn/Gnoix-HongGuoPlugin（AGPL-3.0）拉取
  `Vendor/lvguo`（固定提交 b6a23b0 的上游源码包 + 0001..0005
  本地补丁，sha256 校验），编译 Rust 静态库后以
  `-tags lvguo` 静态链接进 Go 核心（Android 三个 ABI、
  iOS arm64）。未链接的构建（桌面、本地测试）走官网兜底。
- 分发包含本应用的构建产物时，请同时遵守 GPL-3.0 的源码
  提供义务：对应源码即上述上游源码包与补丁，构建脚本为
  `scripts/build_lvguo.py`。
- 本应用不内置任何影视内容、账号、Cookie 或 DRM 密钥；
  红果内容由运行时向官方接口请求，权利归原权利方。

## 发现页封面

发现页（豆瓣榜单）封面走 Go 核心封面通道下载与磁盘
缓存（借道内置红果源 id 过 cover 动作门禁，条目 id 带
`discover-` 前缀隔离），失败回退 `Image.network` 直连。
豆瓣图床防盗链苛刻（无 Referer 418、Dart UA 418，浏览器
UA+Referer 才 200），真机直连封面全空白；Go 通道带
HTTP/2、浏览器传输与豆瓣 Referer（红果 provider 的
`CoverReferer` 按域名给出）。图床 host 固定 img9 保
缓存身份稳定。

## 在线仓库

- 主索引 zhao-zg/index（带 `path` 子目录与 `category`/`kind`
  分类字段），旧 guoapp-modules/index 合并兜底，两份合并
  去重，任一拉不到不影响另一份；多镜像竞速，文件 sha256
  校验。
- 模块源「在线仓库」区按分类 chips 筛选（影视/短剧/动漫/
  直播/漫画/小说/图集/音频/服务，带计数），可安装全部或
  本分类全部（批量逐个安装，失败跳过汇总）。
- 漫画/小说/图集等非视频 kind 与接口版本超出支持范围的
  模块会展示但不可安装。
