package com.guoapp

import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.content.Context
import android.os.Build
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.PrintWriter
import java.io.StringWriter
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * 崩溃日志（安卓）：未捕获异常（Java/Kotlin/JAR 爬虫线程等）
 * 落盘 filesDir/crash/android-crash.log，下次启动经
 * duanju/crashlog 通道读出，与 Dart/Go 日志合并导出。
 * native 崩溃（SIGSEGV 等）与系统杀进程（LMK/ANR）没有
 * Java 栈，靠 ApplicationExitInfo 历史退出原因（API 30+）
 * 在下次启动补记；logcat 尾部尽力而为（普通应用只能读
 * 自己进程的日志，读不到不报错）。
 */
object CrashLogBridge {
    private const val TAG = "CrashLog"
    private const val MAX_BYTES = 512 * 1024
    private var installed = false

    fun install(context: Context) {
        if (installed) return
        installed = true
        val appContext = context.applicationContext
        val previous = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, error ->
            try {
                append(
                    appContext,
                    buildString {
                        appendLine("[${stamp()}] 未捕获异常 线程=${thread.name}")
                        appendLine(stackText(error))
                    },
                )
            } catch (_: Throwable) {
            }
            // 交回原 handler：保持系统崩溃弹窗/进程退出行为不变。
            if (previous != null) {
                previous.uncaughtException(thread, error)
            } else {
                android.os.Process.killProcess(android.os.Process.myPid())
            }
        }
        // 上次退出原因补记放后台：不拖慢启动。
        Thread({ recordExitInfo(appContext) }, "crash-exit-info").start()
    }

    fun register(context: Context, messenger: BinaryMessenger) {
        MethodChannel(messenger, "duanju/crashlog")
            .setMethodCallHandler { call, result ->
                if (call.method == "collect") {
                    Thread({
                        val text = try {
                            collect(context.applicationContext)
                        } catch (error: Throwable) {
                            "（安卓日志收集失败：${error.message}）"
                        }
                        android.os.Handler(android.os.Looper.getMainLooper())
                            .post { result.success(text) }
                    }, "crash-collect").start()
                } else {
                    result.notImplemented()
                }
            }
    }

    private fun collect(context: Context): String = buildString {
        val file = crashFile(context)
        appendLine("--- 未捕获异常落盘 ---")
        appendLine(tail(file, 256 * 1024).ifBlank { "（无记录）" })
        appendLine("--- 历史退出原因（ApplicationExitInfo） ---")
        appendLine(exitInfoText(context).ifBlank { "（无记录或系统不支持）" })
        appendLine("--- logcat 尾部（本应用，含上次进程，尽力而为） ---")
        appendLine(logcatTail().ifBlank { "（读不到，普通应用权限受限）" })
    }

    private fun recordExitInfo(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return
        try {
            val text = exitInfoText(context)
            if (text.isBlank()) return
            // 只记最新一条且与上次记录不同，避免每次启动重复堆。
            val marker = File(crashDir(context), "exit-info-seen.txt")
            val firstLine = text.lineSequence().firstOrNull() ?: return
            if (marker.exists() && marker.readText() == firstLine) return
            marker.writeText(firstLine)
            append(context, "[${stamp()}] 上次退出原因\n$text\n")
            // 启动即快照 logcat：环形缓冲会轮转，隔久导出
            // 上次崩溃日志可能已被冲掉。
            val snapshot = logcatTail()
            if (snapshot.isNotBlank()) {
                append(context, "[${stamp()}] 启动 logcat 快照\n$snapshot\n")
            }
        } catch (error: Throwable) {
            Log.w(TAG, "exit info record failed", error)
        }
    }

    private fun exitInfoText(context: Context): String {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return ""
        val manager = context.getSystemService(ActivityManager::class.java)
            ?: return ""
        val infos = manager.getHistoricalProcessExitReasons(
            context.packageName, 0, 5,
        )
        return infos.joinToString("\n") { info ->
            val reason = when (info.reason) {
                ApplicationExitInfo.REASON_CRASH -> "Java 崩溃"
                ApplicationExitInfo.REASON_CRASH_NATIVE -> "native 崩溃"
                ApplicationExitInfo.REASON_ANR -> "ANR 无响应"
                ApplicationExitInfo.REASON_LOW_MEMORY -> "内存不足被系统杀（LMK）"
                ApplicationExitInfo.REASON_EXCESSIVE_RESOURCE_USAGE ->
                    "资源占用过高被杀"
                ApplicationExitInfo.REASON_USER_REQUESTED -> "用户主动退出"
                ApplicationExitInfo.REASON_USER_STOPPED -> "用户强行停止"
                ApplicationExitInfo.REASON_SIGNALED -> "收到信号退出"
                ApplicationExitInfo.REASON_EXIT_SELF -> "进程自退出"
                ApplicationExitInfo.REASON_INITIALIZATION_FAILURE ->
                    "初始化失败"
                ApplicationExitInfo.REASON_PERMISSION_CHANGE -> "权限变更"
                ApplicationExitInfo.REASON_OTHER -> "其他"
                else -> "reason=${info.reason}"
            }
            val time = SimpleDateFormat("yyyy-MM-dd HH:mm:ss", Locale.US)
                .format(Date(info.timestamp))
            val head = "$time $reason status=${info.status} " +
                "importance=${info.importance} " +
                "pss=${info.pss}KB rss=${info.rss}KB " +
                "desc=${info.description ?: ""}"
            // API 31+ native 崩溃/ANR 的栈只能从这里取。
            val trace = if (
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                (info.reason == ApplicationExitInfo.REASON_CRASH_NATIVE ||
                    info.reason == ApplicationExitInfo.REASON_ANR ||
                    info.reason == ApplicationExitInfo.REASON_CRASH)
            ) {
                try {
                    info.traceInputStream?.bufferedReader()?.readText()
                        ?.take(64 * 1024).orEmpty()
                } catch (_: Throwable) {
                    ""
                }
            } else {
                ""
            }
            if (trace.isBlank()) head else "$head\n$trace"
        }
    }

    private fun logcatTail(): String {
        // 不按 pid 过滤：导出在闪退后重进的新进程，pid 已变，
        // 上次崩溃日志会被滤掉。普通应用 logd 只放行本 uid，
        // 按 uid 取即可含上次进程残留；旧系统不支持 --uid
        // 时回退无过滤。
        for (command in listOf(
            arrayOf(
                "logcat", "-d", "-t", "2000",
                "--uid=${android.os.Process.myUid()}",
            ),
            arrayOf("logcat", "-d", "-t", "2000"),
        )) {
            try {
                val process = Runtime.getRuntime().exec(command)
                val text = process.inputStream.bufferedReader().readText()
                process.waitFor()
                if (text.isNotBlank()) {
                    return if (text.length > 256 * 1024) {
                        text.takeLast(256 * 1024)
                    } else {
                        text
                    }
                }
            } catch (_: Throwable) {
            }
        }
        return ""
    }

    private fun crashDir(context: Context): File =
        File(context.filesDir, "crash").apply { mkdirs() }

    private fun crashFile(context: Context): File =
        File(crashDir(context), "android-crash.log")

    @Synchronized
    private fun append(context: Context, text: String) {
        val file = crashFile(context)
        if (file.exists() && file.length() > MAX_BYTES) {
            val rotated = File(file.path + ".1")
            if (rotated.exists()) rotated.delete()
            file.renameTo(rotated)
        }
        file.appendText(text)
    }

    private fun tail(file: File, maxBytes: Int): String {
        if (!file.exists()) return ""
        val bytes = file.readBytes()
        val start = if (bytes.size > maxBytes) bytes.size - maxBytes else 0
        return String(bytes, start, bytes.size - start, Charsets.UTF_8)
    }

    private fun stackText(error: Throwable): String {
        val writer = StringWriter()
        error.printStackTrace(PrintWriter(writer))
        return writer.toString()
    }

    private fun stamp(): String =
        SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss", Locale.US).format(Date())
}
