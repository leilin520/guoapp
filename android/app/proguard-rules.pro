-keep class com.google_mlkit_translation.** { *; }
-keep class com.google_mlkit_commons.** { *; }
-keep class com.google.mlkit.** { *; }
-keep class com.google.android.gms.internal.mlkit_translate.** { *; }
-keep class com.google.android.gms.internal.mlkit_common.** { *; }

# TVBox JAR 爬虫宿主 ABI：类名/签名被 jar 按名引用，禁止混淆改名。
-keep class com.github.catvod.** { *; }
# Go JNI 按名 GetMethodID("jarCall") 查 Handler 方法，R8 改名会
# 让 nativeRegister 恒返回 -4（真机日志已证），整类保留。
-keep class com.guoapp.JarSpiderBridge** { *; }
-keep class okhttp3.** { *; }
-keep class okio.** { *; }
-keep class com.google.gson.** { *; }
-keep class org.jsoup.** { *; }
