# Android 签名

构建脚本 `scripts/build_android.py` 的签名选择顺序：

1. 本机 `android/key.properties`（不入库）；
2. 环境变量 `ANDROID_KEYSTORE_PATH` / `ANDROID_KEYSTORE_PASSWORD` /
   `ANDROID_KEY_ALIAS` / `ANDROID_KEY_PASSWORD`（CI 正式签名 Secrets
   经工作流注入）；
3. 以上都没有时，回退到仓库内固定的公开 debug 密钥
   `android/yingguo-debug.p12.b64`（构建时解码为
   `android/yingguo-debug.p12`，已 gitignore）：RSA 2048、自签证书
   `CN=Yingguo Debug`、alias `yingguo`、密码 `yingguo-debug`、
   有效期 10000 天，证书 SHA-256 指纹
   `92:4D:6A:F9:EF:DF:2C:2E:B8:28:02:20:DE:9C:62:E0:E0:B8:A1:43:86:83:52:7F:C9:08:6D:0D:A0:E1:FD:72`。

固定 debug 密钥是为了解决无签名 Secrets 时每轮 CI 随机生成 debug
keystore、APK 签名每轮不同无法覆盖安装的问题。它是公开密钥，
任何人都能取得并签出同签名 APK，仅供自用侧载，不得用于正式发布；
正式发布仍应配置签名 Secrets（有 Secrets 时脚本不回退、不覆盖）。

安装注意：与旧版（随机 debug 签名或正式签名）签名不同的 APK
无法直接覆盖，需先卸载旧版再安装一次；之后同为固定 debug 密钥
签名的构建可直接覆盖升级，数据保留。
