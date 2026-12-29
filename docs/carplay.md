# CarPlay（巨魔安装）

- IPA 内置 `com.apple.developer.carplay-maps` entitlement（导航类是唯一能拿到 CPWindow 自绘区的类别，其余类别只有系统模板、放不了视频），CI 整包 ad-hoc 签名保留该 entitlement。
- 用巨魔（TrollStore）安装：fake-sign 保留 entitlement，车机 CarPlay 首页出现映果图标，点开是平板模式横版界面，可选源/播放视频，与手机同一份数据。
- 限制：普通证书/自签工具重签会剥掉未获 Apple 批准的 CarPlay entitlement，车机不显示；要 CarPlay 必须巨魔装原包、不要再重签。iOS 需巨魔支持的版本范围；车机需支持 CarPlay（有线/无线均可）。行车中请勿操作屏幕，注意安全与当地法规。
