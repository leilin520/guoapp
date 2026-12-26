# 内置红果短剧与在线仓库

## 内置红果

红果短剧是原生内置站源（id `hongguo`），从映果插件版移植：

- 分类列表：红果官网 `hongguoduanju.com/category/{route}` 的 SSR
  数据（真人剧/漫剧/AI剧/漫画），无需签名。
- 搜索、完整分集、取流：lvguo-core 经 C ABI 调用
  `search`/`detail`/`play`，播放地址是核心在 127.0.0.1 上提供的
  解密媒体流；核心同时启动本地 HTTP API（127.0.0.1:8780，
  被占用回退随机端口）。
- 核心不可用时搜索回退官网公开搜索接口，详情回退官网 SSR
  （只有免费试看集，标记 VIP），取流明确报错。
- 默认启用。模块源「已安装」里可停用/删除，停用后在「内置」
  区重新加入。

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
