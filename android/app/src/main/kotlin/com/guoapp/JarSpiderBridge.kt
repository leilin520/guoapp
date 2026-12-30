package com.guoapp

import android.content.Context
import android.os.Handler as AndroidHandler
import android.os.Looper
import android.util.Log
import android.webkit.CookieManager
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import dalvik.system.DexClassLoader
import java.io.File
import java.io.FileOutputStream
import java.io.InputStream
import java.lang.reflect.InvocationTargetException
import java.lang.reflect.Method
import java.lang.reflect.Modifier
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.net.HttpURLConnection
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketTimeoutException
import java.net.URL
import java.net.URLDecoder
import java.util.UUID
import java.security.MessageDigest
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.Callable
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ExecutionException
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Semaphore
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.locks.ReentrantLock
import org.json.JSONArray
import org.json.JSONObject

/**
 * TVBox JAR 爬虫宿主（仅安卓）：Go 核心经 JNI 回调 [Handler.jarCall]，
 * 这里负责 spider jar 下载/缓存/md5 校验、DexClassLoader 加载、
 * 反射调用 com.github.catvod.spider.<类名> 的 TVBox Spider 方法。
 *
 * 协议与 Go 侧 module_jar_source.go 对齐：请求 JSON
 * {jar, md5, className, extend, method, args, moduleId}，成功返回
 * TVBox 方法的 JSON 字符串，失败返回 ERROR_PREFIX + 原因。
 */
object JarSpiderBridge {
    private const val TAG = "JarSpiderBridge"

    // Proxy 单响应上限（流式写出后仅防无限流，512MB）。
    private const val MAX_PROXY_BYTES = 512L * 1024 * 1024

    @JvmStatic
    private external fun nativeRegister(handler: Handler): Int

    @Volatile
    private var handler: Handler? = null

    @Volatile
    private var nativeRegistered = false

    @Volatile
    private var serverSocket: ServerSocket? = null

    @Volatile
    private var serverToken: String = ""

    // serve 有界线程池：慢爬虫占满时新连接直接拒绝关闭，
    // 不再每连接无限新建线程（fd/内存被打爆）。keep-alive
    // 空闲连接最多占 MaxIdleConnsPerHost(4) 个线程、10 秒
    // 超时回收（见 serveRequest），其余线程照常接新连接。
    private val servePool = ThreadPoolExecutor(
        4,
        8,
        60,
        TimeUnit.SECONDS,
        ArrayBlockingQueue(32),
        { runnable ->
            Thread(runnable, "jar-spider-serve").apply { isDaemon = true }
        },
        ThreadPoolExecutor.AbortPolicy(),
    )

    // Proxy 转发独立池：媒体流是长连接，与 jarCall 共用一池
    // 时播放占满线程会饿死打开其他 JAR 源的调用。
    private val proxyPool = ThreadPoolExecutor(
        2,
        8,
        60,
        TimeUnit.SECONDS,
        ArrayBlockingQueue(16),
        { runnable ->
            Thread(runnable, "jar-spider-proxy").apply { isDaemon = true }
        },
        ThreadPoolExecutor.AbortPolicy(),
    )

    // 爬虫执行池：jarCall 在此带超时执行（见 Handler.jarCall），
    // 挂死的爬虫只占自己的线程并被隔离，不堵 serve/JNI 线程。
    // 上限与 Go 侧 jarInFlight(4) 对齐留余量；队列满直接报忙。
    // 低端机 8 路爬虫并行解析大 JSON 易把 PSS 顶到被 LMK 杀
    // （闪退），4 路足够多源并行。
    internal val invokePool = ThreadPoolExecutor(
        4,
        6,
        60,
        TimeUnit.SECONDS,
        ArrayBlockingQueue(24),
        { runnable ->
            Thread(runnable, "jar-spider-invoke").apply { isDaemon = true }
        },
        ThreadPoolExecutor.AbortPolicy(),
    )

    // TVBox Proxy 转发（见 startProxyServer）：最近一个带
    // Proxy 类的 jar 的静态 proxy(Map) 方法与其 loader。
    @Volatile
    private var proxyMethod: Method? = null

    @Volatile
    private var proxyLoader: ClassLoader? = null

    @Volatile
    private var proxySocket: ServerSocket? = null

    /**
     * MainActivity 启动时调用；可重复调用（Activity 重建/引擎
     * 配置时再注册一次）。两条通道并行：
     * 1. JNI nativeRegister 快通道；
     * 2. 127.0.0.1 本地 HTTP 兜底通道——真机出现过 JNI 注册
     *    成功但 Go 侧仍报「宿主未注册」（loadLibrary 与 Dart
     *    FFI dlopen 可能拿到两份 .so、全局状态不共享），HTTP
     *    通道与 .so 份数无关，Dart 初始化时把端口/令牌经
     *    核心请求交给 Go，Go 在 JNI 未注册时改走 HTTP。
     */
    // @Synchronized：并发 register（Activity 重建/引擎配置）
    // 不能建两个 Handler 或重复起服务。
    @Synchronized
    fun register(context: Context) {
        val current = handler ?: Handler(context.applicationContext).also {
            handler = it
        }
        startServer(current)
        if (nativeRegistered) return
        try {
            System.loadLibrary("duanju_core")
            val code = nativeRegister(current)
            if (code == 0) {
                nativeRegistered = true
            } else {
                Log.w(TAG, "nativeRegister failed: $code")
            }
        } catch (error: Throwable) {
            Log.w(TAG, "register failed", error)
        }
    }

    /** 本地 HTTP 兜底通道端点；未启动返回 null。 */
    fun endpoint(context: Context): Map<String, Any>? {
        register(context)
        val socket = serverSocket ?: return null
        if (socket.isClosed) return null
        return mapOf("port" to socket.localPort, "token" to serverToken)
    }

    @Synchronized
    private fun startServer(current: Handler) {
        val existing = serverSocket
        if (existing != null && !existing.isClosed) return
        try {
            val socket = ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
            serverSocket = socket
            serverToken = UUID.randomUUID().toString()
            Thread {
                while (!socket.isClosed) {
                    try {
                        val client = socket.accept()
                        try {
                            servePool.execute { serve(client, current) }
                        } catch (error: RejectedExecutionException) {
                            // 池+队列全满：关连接让 Go 侧快速失败，
                            // 不堆积线程等慢爬虫。
                            Log.w(TAG, "jar server busy, reject", error)
                            try {
                                client.close()
                            } catch (_: Throwable) {
                            }
                        }
                    } catch (error: Throwable) {
                        if (!socket.isClosed) {
                            Log.w(TAG, "jar server accept", error)
                            // accept 持续失败（fd 耗尽等）时避免紧循环刷日志。
                            try {
                                Thread.sleep(200)
                            } catch (_: InterruptedException) {
                            }
                        }
                    }
                }
            }.apply {
                isDaemon = true
                name = "jar-spider-bridge"
                start()
            }
        } catch (error: Throwable) {
            Log.w(TAG, "jar server start failed", error)
        }
    }

    /** 单请求 HTTP：POST /jar，头 X-Jar-Token，体为请求 JSON。 */
    private fun serve(client: Socket, current: Handler) {
        // socket 读写异常必须兜底：慢爬虫执行期间 Go 侧超时
        // 断开连接后回写会 broken pipe，未捕获异常会杀进程。
        try {
            serveRequest(client, current)
        } catch (error: Throwable) {
            Log.w(TAG, "jar server serve", error)
        }
    }

    private fun serveRequest(client: Socket, current: Handler) {
        client.use { socket ->
            // 读超时只管请求头/体到达（Go 侧立即发送）与
            // keep-alive 空闲回收；爬虫执行期间不读 socket，
            // 不受此超时影响。
            socket.soTimeout = 10_000
            val input = BufferedInputStream(socket.getInputStream())
            // keep-alive 连读多请求：Go 侧共享 Transport 复用
            // 连接，省每次调用的 TCP 建连。对方要求 close、
            // 空闲超时或协议异常即关连接。
            while (true) {
                val header = StringBuilder()
                var matched = 0
                try {
                    while (matched < 4) {
                        val byte = input.read()
                        if (byte < 0) return
                        header.append(byte.toChar())
                        matched = when {
                            matched == 0 && byte == '\r'.code -> 1
                            matched == 1 && byte == '\n'.code -> 2
                            matched == 2 && byte == '\r'.code -> 3
                            matched == 3 && byte == '\n'.code -> 4
                            byte == '\r'.code -> 1
                            else -> 0
                        }
                        if (header.length > 16_384) return
                    }
                } catch (_: SocketTimeoutException) {
                    // keep-alive 空闲到期，静默回收线程。
                    return
                }
                var contentLength = 0
                var token = ""
                var closeAfter = false
                for (line in header.toString().split("\r\n")) {
                    val colon = line.indexOf(':')
                    if (colon <= 0) continue
                    val name = line.substring(0, colon).trim().lowercase()
                    val value = line.substring(colon + 1).trim()
                    when (name) {
                        "content-length" ->
                            contentLength = value.toIntOrNull() ?: 0
                        "x-jar-token" -> token = value
                        "connection" ->
                            closeAfter = value.lowercase().contains("close")
                    }
                }
                if (token != serverToken || contentLength !in 1..1_048_576) {
                    respond(socket, 403, "forbidden", keepAlive = false)
                    return
                }
                val body = ByteArray(contentLength)
                var read = 0
                while (read < contentLength) {
                    val count = input.read(body, read, contentLength - read)
                    if (count < 0) return
                    read += count
                }
                val result = current.jarCall(String(body, Charsets.UTF_8))
                respond(socket, 200, result, keepAlive = !closeAfter)
                if (closeAfter) return
            }
        }
    }

    private fun respond(
        socket: Socket,
        code: Int,
        body: String,
        keepAlive: Boolean = false,
    ) {
        val bytes = body.toByteArray(Charsets.UTF_8)
        val head = "HTTP/1.1 $code OK\r\n" +
            "Content-Type: text/plain; charset=utf-8\r\n" +
            "Content-Length: ${bytes.size}\r\n" +
            "Connection: ${if (keepAlive) "keep-alive" else "close"}\r\n\r\n"
        socket.getOutputStream().apply {
            write(head.toByteArray(Charsets.US_ASCII))
            write(bytes)
            flush()
        }
    }


    /**
     * TVBox Proxy 转发：带 com.github.catvod.spider.Proxy 的
     * jar 在 Init 后登记静态 proxy(Map)，这里在
     * 127.0.0.1:9978 起服务转发 /proxy?do=... 请求（TVBox
     * 约定端口，爬虫返回的播放地址多写死该地址；proxy://
     * 形态在 jarCall 结果里改写到这里）。只绑回环；多 jar
     * 时以最近加载的 Proxy 为准（与 TVBox 单 jar 配置一致）。
     * 9978 被占用时明确日志，proxy 地址将无法转发。
     */
    @Synchronized
    internal fun registerProxy(method: Method, loader: ClassLoader) {
        if (proxyMethod != null && proxyLoader !== loader) {
            Log.w(TAG, "jar proxy replaced by newer jar")
        }
        proxyMethod = method
        proxyLoader = loader
        val existing = proxySocket
        if (existing != null && !existing.isClosed) return
        try {
            val socket = ServerSocket(9978, 8, InetAddress.getByName("127.0.0.1"))
            proxySocket = socket
            Thread {
                while (!socket.isClosed) {
                    try {
                        val client = socket.accept()
                        try {
                            proxyPool.execute { serveProxy(client) }
                        } catch (error: RejectedExecutionException) {
                            Log.w(TAG, "jar proxy busy, reject", error)
                            try {
                                client.close()
                            } catch (_: Throwable) {
                            }
                        }
                    } catch (error: Throwable) {
                        if (!socket.isClosed) {
                            Log.w(TAG, "jar proxy accept", error)
                            try {
                                Thread.sleep(200)
                            } catch (_: InterruptedException) {
                            }
                        }
                    }
                }
            }.apply {
                isDaemon = true
                name = "jar-spider-proxy"
                start()
            }
            Log.i(TAG, "jar proxy listening on 127.0.0.1:9978")
        } catch (error: Throwable) {
            // 端口被占等：明确报错日志，proxy:// 与 9978 地址
            // 本次运行无法转发（不静默假装已接）。
            Log.e(TAG, "jar proxy bind 127.0.0.1:9978 failed, proxy urls unavailable", error)
        }
    }

    internal fun proxyReady(): Boolean {
        val socket = proxySocket
        return proxyMethod != null && socket != null && !socket.isClosed
    }

    /** 单请求转发：GET/POST /proxy?k=v... -> Proxy.proxy(Map)。 */
    private fun serveProxy(client: Socket) {
        try {
            client.use { socket ->
                socket.soTimeout = 120_000
                val input = BufferedInputStream(socket.getInputStream())
                val header = StringBuilder()
                var matched = 0
                while (matched < 4) {
                    val byte = input.read()
                    if (byte < 0) return
                    header.append(byte.toChar())
                    matched = when {
                        matched == 0 && byte == '\r'.code -> 1
                        matched == 1 && byte == '\n'.code -> 2
                        matched == 2 && byte == '\r'.code -> 3
                        matched == 3 && byte == '\n'.code -> 4
                        byte == '\r'.code -> 1
                        else -> 0
                    }
                    if (header.length > 16_384) return
                }
                val lines = header.toString().split("\r\n")
                val target = lines.firstOrNull()?.split(' ')?.getOrNull(1) ?: return
                var contentLength = 0
                for (line in lines.drop(1)) {
                    val colon = line.indexOf(':')
                    if (colon <= 0) continue
                    if (line.substring(0, colon).trim().lowercase() ==
                        "content-length"
                    ) {
                        contentLength =
                            line.substring(colon + 1).trim().toIntOrNull() ?: 0
                    }
                }
                val params = HashMap<String, String>()
                val query = target.substringAfter('?', "")
                parseParams(query, params)
                if (contentLength in 1..1_048_576) {
                    val body = ByteArray(contentLength)
                    var read = 0
                    while (read < contentLength) {
                        val count = input.read(body, read, contentLength - read)
                        if (count < 0) break
                        read += count
                    }
                    // 表单体并入参数（少数爬虫 POST 取参）。
                    parseParams(String(body, 0, read, Charsets.UTF_8), params)
                }
                val method = proxyMethod
                if (method == null) {
                    respond(socket, 503, "jar proxy not registered")
                    return
                }
                try {
                    val result = withTccl(proxyLoader) {
                        method.invoke(null, params)
                    }
                    writeProxyResult(socket, result)
                } catch (error: Throwable) {
                    // 关闭前回 500，播放器能看到失败而非空响应。
                    Log.w(TAG, "jar proxy invoke", error)
                    respond(
                        socket,
                        500,
                        "jar proxy error: ${rootCause(error).message}",
                    )
                }
            }
        } catch (error: Throwable) {
            // 读请求阶段失败/连接已断：无从回写，只记日志。
            Log.w(TAG, "jar proxy serve", error)
        }
    }

    private fun parseParams(text: String, into: HashMap<String, String>) {
        if (text.isBlank()) return
        for (pair in text.split('&')) {
            if (pair.isEmpty()) continue
            val eq = pair.indexOf('=')
            val key = if (eq >= 0) pair.substring(0, eq) else pair
            val value = if (eq >= 0) pair.substring(eq + 1) else ""
            try {
                into[URLDecoder.decode(key, "UTF-8")] =
                    URLDecoder.decode(value, "UTF-8")
            } catch (_: Throwable) {
                into[key] = value
            }
        }
    }

    /**
     * Proxy.proxy 返回 Object[]：[状态码, MIME, 体
     * (InputStream/String/ByteArray), 头 Map(可选)]，
     * 与 TVBox/FongMi 约定一致；非数组按纯文本体处理。
     * InputStream 流式 chunked 写出，不再整段读进内存
     * （旧实现 64MB 全内存：大分片既吃内存又在超限时
     * 整段失败）；已知长度的 ByteArray/String 用
     * Content-Length。总字节仍设上限防无限流占连接。
     */
    private fun writeProxyResult(socket: Socket, result: Any?) {
        var code = 200
        var mime = "application/octet-stream"
        var body: Any? = result
        var headers: Map<*, *>? = null
        if (result is Array<*>) {
            code = (result.getOrNull(0) as? Number)?.toInt() ?: 200
            mime = result.getOrNull(1) as? String ?: mime
            body = result.getOrNull(2)
            headers = result.getOrNull(3) as? Map<*, *>
        }
        val knownBytes = when (body) {
            null -> ByteArray(0)
            is ByteArray -> body
            is String -> body.toByteArray(Charsets.UTF_8)
            is InputStream -> null
            else -> body.toString().toByteArray(Charsets.UTF_8)
        }
        if (knownBytes != null && knownBytes.size > MAX_PROXY_BYTES) {
            throw IllegalStateException("jar proxy response too large")
        }
        val head = StringBuilder()
        head.append("HTTP/1.1 $code OK\r\n")
        head.append("Content-Type: $mime\r\n")
        headers?.forEach { (key, value) ->
            val name = key?.toString() ?: return@forEach
            val lower = name.lowercase()
            if (lower == "content-length" || lower == "content-type" ||
                lower == "connection" || lower == "transfer-encoding"
            ) {
                return@forEach
            }
            val text = when (value) {
                is List<*> -> value.firstOrNull()?.toString()
                else -> value?.toString()
            } ?: return@forEach
            // 头值防注入：去掉 CR/LF。
            head.append("$name: ${text.replace("\r", "").replace("\n", "")}\r\n")
        }
        val output = BufferedOutputStream(socket.getOutputStream())
        if (knownBytes != null) {
            head.append("Content-Length: ${knownBytes.size}\r\n")
            head.append("Connection: close\r\n\r\n")
            output.write(head.toString().toByteArray(Charsets.US_ASCII))
            output.write(knownBytes)
            output.flush()
            return
        }
        head.append("Transfer-Encoding: chunked\r\n")
        head.append("Connection: close\r\n\r\n")
        output.write(head.toString().toByteArray(Charsets.US_ASCII))
        val stream = body as InputStream
        stream.use { input ->
            val buffer = ByteArray(64 * 1024)
            var total = 0L
            while (true) {
                val read = input.read(buffer)
                if (read < 0) break
                if (read == 0) continue
                total += read
                if (total > MAX_PROXY_BYTES) {
                    // 已写出部分无法改状态码：断连接让播放器
                    // 明确失败，不静默截断冒充完整分片。
                    throw IllegalStateException(
                        "jar proxy response too large (${MAX_PROXY_BYTES / 1024 / 1024}MB)",
                    )
                }
                output.write(
                    "${read.toString(16)}\r\n".toByteArray(Charsets.US_ASCII),
                )
                output.write(buffer, 0, read)
                output.write("\r\n".toByteArray(Charsets.US_ASCII))
                output.flush()
            }
        }
        output.write("0\r\n\r\n".toByteArray(Charsets.US_ASCII))
        output.flush()
    }

    internal fun rootCause(error: Throwable): Throwable {
        var cause = error
        while (cause is InvocationTargetException) {
            cause = cause.targetException ?: break
        }
        return cause
    }

    /** TCCL 切到 jar loader 执行后恢复（Init/Proxy/爬虫方法）。 */
    internal inline fun <T> withTccl(loader: ClassLoader?, block: () -> T): T {
        if (loader == null) return block()
        val thread = Thread.currentThread()
        val previous = thread.contextClassLoader
        thread.contextClassLoader = loader
        try {
            return block()
        } finally {
            thread.contextClassLoader = previous
        }
    }

    class Handler(private val context: Context) {
        // 实例与其公平锁：TVBox 爬虫普遍非线程安全，同实例
        // 方法仍串行（与 TVBox 一致），但用公平锁避免排队
        // 调用被后来者插队饿死；不同源/实例互不阻塞。
        private class Holder(
            val spider: Any,
            val loaderKey: String,
            val loader: ClassLoader,
        ) {
            val lock = ReentrantLock(true)

            @Volatile
            var lastUsedAt: Long = System.currentTimeMillis()
        }

        private val loaders = ConcurrentHashMap<String, ClassLoader>()
        private val instances = ConcurrentHashMap<String, Holder>()
        // 按键细粒度锁替代全局锁：创建 A 源实例/下载 A jar
        // 不再阻塞 B 源首调（旧 synchronized(instances) /
        // synchronized(loaders) / downloadLock 均为全局）。
        private val instanceLocks = ConcurrentHashMap<String, Any>()
        // Amns 系爬虫把 host/token/cookie 放静态字段，init 时
        // 按 ext 写入；同 jar 同类多站共用类加载器，静态状态
        // 全类一份。类级锁串行同类调用，实例切换时重跑
        // writeSiteKey+init（对齐 FongMi 每次取用都 init），
        // 防别的站 init 覆盖后拿错配置解密/请求。
        private val classLocks = ConcurrentHashMap<String, Any>()
        private val lastInitInstance = ConcurrentHashMap<String, String>()
        private val loaderLocks = ConcurrentHashMap<String, Any>()
        private val downloadLocks = ConcurrentHashMap<String, Any>()
        // md5 结果按 path+mtime+len 缓存：ensureJar 不再每次
        // 创建实例都全文件哈希（大 jar 数十 MB 的读盘+哈希）。
        private data class Md5Entry(
            val modified: Long,
            val length: Long,
            val md5: String,
        )

        private val md5Cache = ConcurrentHashMap<String, Md5Entry>()
        // 反射 Method 缓存（含未找到的负缓存）：searchContent
        // 三参探测等每次调用沿继承链抛 NoSuchMethodException
        // 的查找只做一次。键含 loader 身份，jar 更新不串。
        private val methodCache = ConcurrentHashMap<String, Method>()
        private val missingMethods = ConcurrentHashMap<String, Boolean>()
        // Init 失败负缓存：失败 jar 不再每次调用都重建 loader
        // 并把 Init 重试 3 遍（+sleep），60 秒内快速失败。
        private data class InitFailure(val at: Long, val message: String)

        private val initFailures = ConcurrentHashMap<String, InitFailure>()

        private fun lockFor(
            locks: ConcurrentHashMap<String, Any>,
            key: String,
        ): Any = locks.computeIfAbsent(key) { Any() }

        /**
         * Go 线程调用，必须同步返回。执行放 invokePool 并带
         * 超时：超时隔离毒化该实例（下次调用重建，挂死线程
         * 只占池中一格），不再让后续调用在实例锁上无限排队；
         * Error（含 OOM）同样毒化并降级为错误串，不杀进程。
         * 超时 52 秒先于 Go 侧 55 秒，错误原因可达用户。
         */
        fun jarCall(requestJson: String): String {
            val request = try {
                JSONObject(requestJson)
            } catch (error: Throwable) {
                return ERROR_PREFIX + friendly(error)
            }
            val key = instanceKey(request)
            // invoked 只在真正进爬虫方法前置位：排队（池/同类
            // 锁）超时不误杀健康实例、不触发重建重 init。
            val invoked = AtomicBoolean(false)
            val deadline =
                System.currentTimeMillis() + INVOKE_TIMEOUT_MS
            val future = try {
                JarSpiderBridge.invokePool.submit(Callable {
                    execute(request, deadline, invoked)
                })
            } catch (error: RejectedExecutionException) {
                Log.w(TAG, "jar invoke pool busy", error)
                return ERROR_PREFIX + "JAR 爬虫并发已满，请稍后重试"
            }
            return try {
                future.get(INVOKE_TIMEOUT_MS, TimeUnit.MILLISECONDS)
            } catch (error: TimeoutException) {
                future.cancel(true)
                // 仅隔离真正执行过的实例；排队超时不误伤健康实例。
                if (invoked.get()) instances.remove(key)
                Log.w(TAG, "jar invoke timeout, instance evicted: $key")
                ERROR_PREFIX + "JAR 爬虫执行超时（${INVOKE_TIMEOUT_MS / 1000} 秒），" +
                    "已隔离该实例，请重试"
            } catch (error: ExecutionException) {
                // Error 的实例毒化在 execute 内完成。错误带
                // 类名/方法/首栈帧，截图即可定位是源还是传参。
                val cause = JarSpiderBridge.rootCause(error.cause ?: error)
                val frame = cause.stackTrace.firstOrNull()
                    ?.let { " @${it.className.substringAfterLast('.')}.${it.methodName}:${it.lineNumber}" }
                    ?: ""
                ERROR_PREFIX + friendly(error.cause ?: error) +
                    "（${request.optString("className")}.${request.optString("method")}$frame）"
            } catch (error: InterruptedException) {
                Thread.currentThread().interrupt()
                future.cancel(true)
                ERROR_PREFIX + "JAR 爬虫调用被中断"
            } catch (error: Throwable) {
                ERROR_PREFIX + friendly(error)
            }
        }

        private fun instanceKey(request: JSONObject): String =
            "${request.optString("moduleId")}|${request.optString("jar")}|" +
                "${request.optString("md5")}|${request.optString("className")}|" +
                "${request.optString("extend")}|${request.optString("siteKey")}"

        private val sniffGate = Semaphore(2)

        /**
         * parse=1 解析页 WebView 嗅探（花卷等）：隐藏 WebView
         * 加载解析页，拦截请求里首个 m3u8/mp4/flv/mpd 直链
         * 返回 {url, header}。主线程建 WebView，invoke 线程
         * 等待结果；8 秒超时/失败抛错回落明确提示。
         */
        private fun sniff(request: JSONObject): String {
            val args = request.optJSONArray("args") ?: JSONArray()
            val pageUrl = args.optString(0)
            if (!pageUrl.startsWith("http")) {
                throw IllegalStateException("解析页地址无效")
            }
            val header = args.optJSONObject(1) ?: JSONObject()
            if (!sniffGate.tryAcquire()) {
                throw IllegalStateException("解析页嗅探并发已满，请稍后重试")
            }
            val done = CountDownLatch(1)
            try {
                val latch = CountDownLatch(1)
                val found = java.util.concurrent.atomic.AtomicReference<String?>(null)
                val pattern = Regex(
                    """\.(m3u8|mp4|flv|mpd)(\?|#|$)""",
                    RegexOption.IGNORE_CASE,
                )
                fun hit(url: String?) {
                    if (url.isNullOrBlank()) return
                    if (pattern.containsMatchIn(url) &&
                        found.compareAndSet(null, url)
                    ) {
                        latch.countDown()
                    }
                }
                AndroidHandler(Looper.getMainLooper()).post {
                    try {
                        val webView = WebView(context)
                        webView.settings.javaScriptEnabled = true
                        webView.settings.domStorageEnabled = true
                        webView.settings.mediaPlaybackRequiresUserGesture = false
                        val ua = header.optString("User-Agent")
                            .ifBlank { header.optString("user-agent") }
                        if (ua.isNotBlank()) {
                            webView.settings.userAgentString = ua
                        }
                        webView.webViewClient = object : WebViewClient() {
                            override fun shouldInterceptRequest(
                                view: WebView,
                                req: WebResourceRequest,
                            ): WebResourceResponse? {
                                hit(req.url?.toString())
                                return null
                            }

                            override fun shouldOverrideUrlLoading(
                                view: WebView,
                                req: WebResourceRequest,
                            ): Boolean {
                                hit(req.url?.toString())
                                return false
                            }

                            override fun onPageFinished(
                                view: WebView,
                                url: String,
                            ) {
                                // 部分解析页要点播放才出流。
                                view.evaluateJavascript(
                                    "document.querySelectorAll('video')" +
                                        ".forEach(function(v){v.play&&v.play()});" +
                                        "var b=document.querySelector(" +
                                        "'[class*=play],#play,.play');" +
                                        "if(b)b.click();",
                                    null,
                                )
                            }
                        }
                        val headers = mutableMapOf<String, String>()
                        val keys = header.keys()
                        while (keys.hasNext()) {
                            val key = keys.next()
                            headers[key] = header.optString(key)
                        }
                        webView.loadUrl(pageUrl, headers)
                        // 超时/命中后销毁，避免 WebView 泄漏。
                        Thread({
                            try {
                                // sniff 返回（命中/8 秒超时）即销毁，
                                // 不能等满 21 秒：解析页视频已自动
                                // 播放，声音会与正片重叠，超时后
                                // WebView 还会堆积。21 秒只是兜底。
                                done.await(21, TimeUnit.SECONDS)
                            } catch (_: InterruptedException) {
                            }
                            AndroidHandler(Looper.getMainLooper()).post {
                                try {
                                    webView.stopLoading()
                                    webView.destroy()
                                } catch (_: Throwable) {
                                }
                            }
                        }, "jar-sniff-cleanup").apply { isDaemon = true }.start()
                    } catch (_: Throwable) {
                        latch.countDown()
                    }
                }
                if (!latch.await(8, TimeUnit.SECONDS) ||
                    found.get() == null
                ) {
                    throw IllegalStateException(
                        "解析页未嗅探到直链（可能需验证或点击）",
                    )
                }
                val outHeader = JSONObject()
                outHeader.put("referer", pageUrl)
                try {
                    val cookie = CookieManager.getInstance()
                        .getCookie(pageUrl)
                    if (!cookie.isNullOrBlank()) {
                        outHeader.put("cookie", cookie)
                    }
                } catch (_: Throwable) {
                }
                val ua = header.optString("User-Agent")
                    .ifBlank { header.optString("user-agent") }
                if (ua.isNotBlank()) outHeader.put("user-agent", ua)
                return JSONObject()
                    .put("url", found.get())
                    .put("header", outHeader)
                    .toString()
            } finally {
                done.countDown()
                sniffGate.release()
            }
        }

        private fun execute(
            request: JSONObject,
            deadline: Long,
            invoked: AtomicBoolean,
        ): String {
            if (request.optString("method") == "sniff") {
                invoked.set(true)
                return sniff(request)
            }
            val classKey = request.optString("jar") + "|" +
                request.optString("md5") + "|" +
                request.optString("className")
            return synchronized(lockFor(classLocks, classKey)) {
                executeLocked(request, classKey, deadline, invoked)
            }
        }

        private fun executeLocked(
            request: JSONObject,
            classKey: String,
            deadline: Long,
            invoked: AtomicBoolean,
        ): String {
            // 清掉池线程可能残留的中断标志（上一个超时任务
            // cancel(true) 的余波），避免误伤本次爬虫调用。
            Thread.interrupted()
            val jarUrl = request.optString("jar")
            val jarMd5 = request.optString("md5")
            val className = request.optString("className")
            val extend = request.optString("extend")
            val siteKey = request.optString("siteKey")
            val method = request.optString("method")
            val args = request.optJSONArray("args") ?: JSONArray()
            // 同类锁排队已耗尽时限：直接放弃，不再执行已被
            // 调用方丢弃的请求占锁拖住后续调用。
            if (System.currentTimeMillis() >= deadline) {
                throw InterruptedException("jar invoke queued past deadline")
            }
            var holder = spiderInstance(
                instanceKey(request), jarUrl, jarMd5, className, extend, siteKey,
            )
            val result = try {
                holder.lock.lock()
                try {
                    // 排队等锁期间已超时被 cancel：不再执行
                    // 爬虫占实例，结果反正已被调用方丢弃。
                    if (Thread.currentThread().isInterrupted ||
                        System.currentTimeMillis() >= deadline
                    ) {
                        throw InterruptedException("jar invoke cancelled while queued")
                    }
                    holder.lastUsedAt = System.currentTimeMillis()
                    JarSpiderBridge.withTccl(
                        holder.spider.javaClass.classLoader,
                    ) {
                        if (lastInitInstance[classKey] !=
                            instanceKey(request)
                        ) {
                            val fallback = extend.takeIf { value ->
                                value.length in 1..64 &&
                                    value.matches(
                                        Regex("[A-Za-z0-9_.-]+"),
                                    )
                            } ?: ""
                            writeSiteKey(
                                holder.spider,
                                siteKey.ifBlank { fallback },
                            )
                            initSpider(holder.spider, extend)
                            lastInitInstance[classKey] =
                                instanceKey(request)
                        }
                        invoked.set(true)
                        invoke(holder.spider, method, args)
                    }
                } finally {
                    holder.lock.unlock()
                }
            } catch (error: Throwable) {
                val cause = JarSpiderBridge.rootCause(error)
                // detailContent 数组越界（length=2; index=2 一类）：
                // 多为实例状态/siteKey 缺失时爬虫内部拆分失败。
                // 换全新实例（重 init、已写 siteKey）重试一次，
                // 仍失败才把带类名/方法的错误抛给用户。
                if (method == "detailContent" &&
                    (cause is ArrayIndexOutOfBoundsException ||
                        cause is IndexOutOfBoundsException)
                ) {
                    instances.remove(instanceKey(request), holder)
                    holder = spiderInstance(
                        instanceKey(request), jarUrl, jarMd5, className,
                        extend, siteKey,
                    )
                    return executeOnce(
                        holder, method, args, request, deadline, invoked,
                    )
                }
                // Error（OOM/链接错误等）后实例状态不可信，毒化
                // 重建；普通 Exception 多为网络/站点问题，保留
                // 实例与 init 状态（与 TVBox 一致）。
                if (cause is Error) {
                    instances.remove(instanceKey(request), holder)
                }
                throw error
            }
            val text = result?.toString()?.takeIf { it.isNotBlank() } ?: "{}"
            if (text.length > MAX_RESULT_CHARS) {
                throw IllegalStateException(
                    "JAR 爬虫返回过大（超过 ${MAX_RESULT_CHARS / 1024 / 1024}M 字符），已拒绝",
                )
            }
            return rewriteProxyUrls(text)
        }

        private fun spiderInstance(
            key: String,
            jarUrl: String,
            jarMd5: String,
            className: String,
            extend: String,
            siteKey: String,
        ): Holder {
            // key 含 jarMd5：同 URL 更新 jar 后必须重下重建，
            // 否则进程内一直跑旧代码、重启才生效。
            instances[key]?.let { return it }
            // 同键创建加锁双重检查（防双 init/锁分裂），不同
            // 键互不阻塞。
            synchronized(lockFor(instanceLocks, key)) {
                instances[key]?.let { return it }
                val jarFile = ensureJar(jarUrl, jarMd5)
                val (loader, loaderKey) = classLoader(jarFile)
                val clazz = loadSpiderClass(loader, className)
                val instance = JarSpiderBridge.withTccl(loader) {
                    clazz.getDeclaredConstructor().apply {
                        isAccessible = true
                    }.newInstance().also {
                        // FongMi/TVBox 在 init 前写 Spider.siteKey；
                        // 旧模块没带 siteKey 时退用 extend（aowu 等
                        // 配置 ext 多与 key 同名），避免爬虫查不到
                        // 站点配置在 detail 里数组越界。
                        val fallback = extend.takeIf { value ->
                            value.length in 1..64 &&
                                value.matches(Regex("[A-Za-z0-9_.-]+"))
                        } ?: ""
                        writeSiteKey(it, siteKey.ifBlank { fallback })
                        initSpider(it, extend)
                    }
                }
                val holder = Holder(instance, loaderKey, loader)
                instances[key] = holder
                // 创建时已 init：登记为该类最近 init 的实例，
                // 首调不再重跑 init（Amns 等 init 非幂等，
                // 二次 init 会覆盖 token/host 致 homeContent
                // 拿空响应 Gson End of input）。
                lastInitInstance["$jarUrl|$jarMd5|$className"] = key
                evictIdleInstances(keepKey = key)
                return holder
            }
        }

        private fun loadSpiderClass(loader: ClassLoader, className: String): Class<*> {
            val candidates = linkedSetOf<String>()
            if (className.contains('.')) candidates.add(className)
            candidates.add("com.github.catvod.spider.$className")
            candidates.add(className)
            var lastError: Throwable? = null
            for (candidate in candidates) {
                try {
                    // loader.loadClass：不触发静态初始化，类缺失/
                    // 依赖缺失的真实异常原样保留在 cause 链。
                    return loader.loadClass(candidate)
                } catch (error: Throwable) {
                    if (lastError != null && lastError !== error) {
                        error.addSuppressed(lastError)
                    }
                    lastError = error
                }
            }
            throw IllegalStateException(
                "spider jar 里找不到爬虫类 $className（已试 ${candidates.joinToString()}）：" +
                    "${lastError?.javaClass?.simpleName}: ${lastError?.message}",
                lastError,
            )
        }

        private fun writeSiteKey(instance: Any, siteKey: String) {
            if (siteKey.isBlank()) return
            var current: Class<*>? = instance.javaClass
            while (current != null) {
                try {
                    val field = current.getDeclaredField("siteKey")
                    field.isAccessible = true
                    field.set(instance, siteKey)
                    return
                } catch (_: NoSuchFieldException) {
                    current = current.superclass
                } catch (_: Throwable) {
                    return
                }
            }
        }

        private fun executeOnce(
            holder: Holder,
            method: String,
            args: JSONArray,
            request: JSONObject,
            deadline: Long,
            invoked: AtomicBoolean,
        ): String {
            val result = try {
                holder.lock.lock()
                try {
                    if (System.currentTimeMillis() >= deadline) {
                        throw InterruptedException(
                            "jar invoke queued past deadline",
                        )
                    }
                    holder.lastUsedAt = System.currentTimeMillis()
                    JarSpiderBridge.withTccl(
                        holder.spider.javaClass.classLoader,
                    ) {
                        invoked.set(true)
                        invoke(holder.spider, method, args)
                    }
                } finally {
                    holder.lock.unlock()
                }
            } catch (error: Throwable) {
                if (JarSpiderBridge.rootCause(error) is Error) {
                    instances.remove(instanceKey(request), holder)
                }
                throw error
            }
            val text = result?.toString()?.takeIf { it.isNotBlank() } ?: "{}"
            if (text.length > MAX_RESULT_CHARS) {
                throw IllegalStateException(
                    "JAR 爬虫返回过大（超过 ${MAX_RESULT_CHARS / 1024 / 1024}M 字符），已拒绝",
                )
            }
            return rewriteProxyUrls(text)
        }

        private fun initSpider(instance: Any, extend: String) {
            val clazz = instance.javaClass
            val attempts: List<Pair<Array<Class<*>>, Array<Any?>>> = listOf(
                arrayOf<Class<*>>(Context::class.java, String::class.java) to arrayOf<Any?>(context, extend),
                arrayOf<Class<*>>(String::class.java) to arrayOf<Any?>(extend),
                arrayOf<Class<*>>(Context::class.java) to arrayOf<Any?>(context),
            )
            for ((types, values) in attempts) {
                val method = findMethod(clazz, "init", types) ?: continue
                method.isAccessible = true
                method.invoke(instance, *values)
                return
            }
            // 没有 init 的爬虫直接用，extend 忽略。
        }

        private fun invoke(spider: Any, method: String, args: JSONArray): Any? {
            val clazz = spider.javaClass
            fun arg(index: Int): Any? = if (index < args.length()) args.opt(index) else null
            fun text(index: Int): String = arg(index)?.toString() ?: ""
            fun bool(index: Int): Boolean = arg(index) as? Boolean ?: false
            fun stringList(index: Int): List<String> {
                val array = arg(index) as? JSONArray ?: return emptyList()
                return (0 until array.length()).map { array.opt(it)?.toString() ?: "" }
            }
            fun stringMap(index: Int): HashMap<String, String> {
                val map = HashMap<String, String>()
                val obj = arg(index) as? JSONObject ?: return map
                val keys = obj.keys()
                while (keys.hasNext()) {
                    val key = keys.next()
                    map[key] = obj.opt(key)?.toString() ?: ""
                }
                return map
            }
            val call: Pair<Array<Class<*>>, Array<Any?>> = when (method) {
                "homeContent" ->
                    arrayOf<Class<*>>(Boolean::class.javaPrimitiveType!!) to arrayOf<Any?>(bool(0))
                "homeVideoContent" ->
                    emptyArray<Class<*>>() to emptyArray<Any?>()
                "categoryContent" ->
                    arrayOf<Class<*>>(
                        String::class.java,
                        String::class.java,
                        Boolean::class.javaPrimitiveType!!,
                        HashMap::class.java,
                    ) to arrayOf<Any?>(text(0), text(1), bool(2), stringMap(3))
                "detailContent" ->
                    arrayOf<Class<*>>(List::class.java) to arrayOf<Any?>(stringList(0))
                "searchContent" -> {
                    // 新版三参（带页码），旧版两参；先试三参。
                    val three = findMethod(
                        clazz,
                        method,
                        arrayOf(
                            String::class.java,
                            Boolean::class.javaPrimitiveType!!,
                            String::class.java,
                        ),
                    )
                    if (three != null) {
                        three.isAccessible = true
                        return three.invoke(spider, text(0), bool(1), text(2))
                    }
                    arrayOf<Class<*>>(String::class.java, Boolean::class.javaPrimitiveType!!) to
                        arrayOf<Any?>(text(0), bool(1))
                }
                "playerContent" ->
                    arrayOf<Class<*>>(String::class.java, String::class.java, List::class.java) to
                        arrayOf<Any?>(text(0), text(1), stringList(2))
                else -> throw IllegalArgumentException("JAR 调用方法 $method 不支持")
            }
            val target = findMethod(clazz, method, call.first)
                ?: throw NoSuchMethodException("爬虫类没有方法 $method")
            target.isAccessible = true
            return target.invoke(spider, *call.second)
        }

        /**
         * 沿继承链找方法（Spider 基类方法多在父类声明），
         * 结果与未找到都缓存：每次调用不再重复反射查找/
         * 抛 NoSuchMethodException 沿链重试。
         */
        private fun findMethod(
            clazz: Class<*>,
            name: String,
            types: Array<Class<*>>,
        ): Method? {
            val key = "${System.identityHashCode(clazz.classLoader)}|" +
                "${clazz.name}|$name|" +
                types.joinToString(",") { it.name }
            methodCache[key]?.let { return it }
            if (missingMethods.containsKey(key)) return null
            var current: Class<*>? = clazz
            while (current != null) {
                try {
                    val method = current.getDeclaredMethod(name, *types)
                    method.isAccessible = true
                    methodCache[key] = method
                    return method
                } catch (_: NoSuchMethodException) {
                    current = current.superclass
                }
            }
            missingMethods[key] = true
            return null
        }

        private fun classLoader(
            jarFile: File,
        ): Pair<ClassLoader, String> {
            val key = "${jarFile.absolutePath}|${jarFile.length()}|${jarFile.lastModified()}"
            loaders[key]?.let { return it to key }
            // 同 jar 并发首调不能建两个 DexClassLoader（同一
            // jar 两份类、静态状态分裂）；不同 jar 互不阻塞。
            synchronized(lockFor(loaderLocks, key)) {
                loaders[key]?.let { return it to key }
                val failure = initFailures[key]
                if (failure != null &&
                    System.currentTimeMillis() - failure.at < INIT_FAILURE_TTL_MS
                ) {
                    throw IllegalStateException(failure.message)
                }
                val optimized = File(context.codeCacheDir, "jar-dex").apply { mkdirs() }
                // Android 14+ 要求动态加载的 dex 文件只读，否则抛异常。
                jarFile.setReadOnly()
                // parent=宿主类加载器：jar 爬虫继承宿主
                // com.github.catvod.crawler.Spider 并引用
                // okhttp3/gson/jsoup，均由宿主提供（FongMi 同构）。
                // librarySearchPath 给 optimized 目录，jar 内
                // native 库可被 System.loadLibrary 找到。
                com.github.catvod.utils.Prefers.init(context)
                val loader = DexClassLoader(
                    jarFile.absolutePath,
                    optimized.absolutePath,
                    optimized.absolutePath,
                    context.classLoader,
                )
                // 缓存前先 Init：失败不缓存 loader（不拿半初始
                // 化的用），但记负缓存 60 秒快速失败，避免每次
                // 调用重建 loader + Init 重试 3 遍拖慢报错。
                try {
                    initJar(loader)
                } catch (error: Throwable) {
                    initFailures[key] = InitFailure(
                        System.currentTimeMillis(),
                        error.message ?: "spider jar Init 初始化失败",
                    )
                    throw error
                }
                initFailures.remove(key)
                loaders[key] = loader
                return loader to key
            }
        }

        /**
         * 实例/loader 有界保留：浏览多个 JAR 源后每个 jar 的
         * DexClassLoader+爬虫静态缓存常驻是 PSS 只涨不落、
         * 低端机被 LMK 杀（闪退）的主因。超过上限淘汰最久
         * 未用且未在执行的实例；其 loader 无其他实例引用时
         * 一并放开（methodCache 的 Method 引用也要清，否则
         * 类加载器仍被钉住无法回收）。淘汰后重开该源会
         * 重建实例+loader（jar 文件已缓存，不重下）。
         */
        private fun evictIdleInstances(keepKey: String) {
            while (instances.size > MAX_INSTANCES) {
                // tryLock 成功才淘汰：与正在执行的实例竞态时
                // 跳过它看下一个，不在执行中途摘实例/loader。
                var victim: Map.Entry<String, Holder>? = null
                val candidates = instances.entries
                    .filter { it.key != keepKey }
                    .sortedBy { it.value.lastUsedAt }
                for (candidate in candidates) {
                    if (candidate.value.lock.tryLock()) {
                        victim = candidate
                        break
                    }
                }
                if (victim == null) return
                val removed = instances.remove(victim.key, victim.value)
                victim.value.lock.unlock()
                if (!removed) return
                val loaderKey = victim.value.loaderKey
                if (instances.values.any { it.loaderKey == loaderKey }) {
                    continue
                }
                loaders.remove(loaderKey, victim.value.loader)
                val prefix =
                    "${System.identityHashCode(victim.value.loader)}|"
                methodCache.keys.removeIf { it.startsWith(prefix) }
                missingMethods.keys.removeIf { it.startsWith(prefix) }
            }
        }

        /**
         * jar 级初始化：静态 com.github.catvod.spider.Init
         * .init(applicationContext)（TVBox 约定，许多爬虫靠它
         * 拿 Context/起本地服务，不调则 homeContent 等直接空
         * 或崩）。Init 类不存在跳过；Init 存在但无静态
         * init(Context) 同样跳过并记日志。失败重试 2 次
         * （间隔 200ms，本方法只在后台线程调用：Go 线程/
         * serve 线程池），仍失败抛带 cause 的异常且调用方
         * 不缓存 loader。Init 成功后探测 Proxy 并登记转发。
         * 带签名/防盗校验的 jar 在此或爬虫方法里会明确失败，
         * 不做任何绕过（见 friendly）。
         */
        private fun initJar(loader: ClassLoader) {
            val initClass = try {
                loader.loadClass("com.github.catvod.spider.Init")
            } catch (error: ClassNotFoundException) {
                Log.i(TAG, "jar has no Init class, skip")
                registerProxyIfPresent(loader)
                return
            } catch (error: NoClassDefFoundError) {
                Log.w(TAG, "jar Init class unloadable, skip", error)
                registerProxyIfPresent(loader)
                return
            }
            val initMethod = try {
                initClass.getMethod("init", Context::class.java)
            } catch (error: NoSuchMethodException) {
                Log.w(TAG, "jar Init has no static init(Context), skip", error)
                registerProxyIfPresent(loader)
                return
            }
            if (!Modifier.isStatic(initMethod.modifiers)) {
                Log.w(TAG, "jar Init.init(Context) not static, skip")
                registerProxyIfPresent(loader)
                return
            }
            initMethod.isAccessible = true
            var lastError: Throwable? = null
            // 首试 + 重试 2 次。
            for (attempt in 1..3) {
                try {
                    JarSpiderBridge.withTccl(loader) {
                        initMethod.invoke(null, context.applicationContext)
                    }
                    lastError = null
                    break
                } catch (error: Throwable) {
                    lastError = JarSpiderBridge.rootCause(error)
                    Log.w(TAG, "jar Init failed attempt $attempt/3", lastError)
                    if (attempt < 3) {
                        try {
                            Thread.sleep(200)
                        } catch (_: InterruptedException) {
                            Thread.currentThread().interrupt()
                            break
                        }
                    }
                }
            }
            if (lastError != null) {
                throw IllegalStateException(
                    "spider jar Init 初始化失败（已重试 2 次）：" +
                        "${lastError.javaClass.simpleName}: ${lastError.message}" +
                        antiTamperHint(lastError),
                    lastError,
                )
            }
            registerProxyIfPresent(loader)
        }

        /** Init 后取 Proxy.proxy(Map)，存在则登记 9978 转发。 */
        private fun registerProxyIfPresent(loader: ClassLoader) {
            try {
                val proxyClass =
                    loader.loadClass("com.github.catvod.spider.Proxy")
                val method = proxyClass.getMethod("proxy", Map::class.java)
                if (!Modifier.isStatic(method.modifiers)) {
                    Log.w(TAG, "jar Proxy.proxy(Map) not static, proxy unavailable")
                    return
                }
                method.isAccessible = true
                JarSpiderBridge.registerProxy(method, loader)
            } catch (error: ClassNotFoundException) {
                Log.i(TAG, "jar has no Proxy class")
            } catch (error: NoSuchMethodException) {
                Log.w(TAG, "jar Proxy has no proxy(Map), proxy unavailable", error)
            } catch (error: Throwable) {
                Log.w(TAG, "jar Proxy probe failed, proxy unavailable", error)
            }
        }

        /**
         * 结果里的 proxy:// 地址改写到本地 9978 转发
         * （proxy://do=... -> http://127.0.0.1:9978/proxy?do=...）。
         * Proxy 未登记/9978 未绑上时不改写并明确日志，避免
         * 把地址改到死端口假装可用。
         */
        private fun rewriteProxyUrls(text: String): String {
            if (!text.contains("proxy://")) return text
            if (!JarSpiderBridge.proxyReady()) {
                Log.w(
                    TAG,
                    "spider returned proxy:// url but jar Proxy " +
                        "unavailable (no Proxy class or 9978 bind failed)",
                )
                return text
            }
            return PROXY_URL.replace(text) { match ->
                val rest = match.groupValues[1].trimStart('/')
                when {
                    rest.startsWith("proxy?") ->
                        "http://127.0.0.1:9978/$rest"
                    rest.contains('=') &&
                        !rest.substringBefore('=').contains('/') ->
                        "http://127.0.0.1:9978/proxy?$rest"
                    else -> "http://127.0.0.1:9978/proxy/$rest"
                }
            }
        }

        private fun antiTamperHint(error: Throwable): String =
            if (looksAntiTamper(error)) {
                "（该 jar 疑似带签名/防盗校验，无法在本应用运行，不做绕过）"
            } else {
                ""
            }

        private fun looksAntiTamper(error: Throwable): Boolean {
            var cause: Throwable? = error
            while (cause != null) {
                if (cause is SecurityException) return true
                val message = cause.message?.lowercase() ?: ""
                if (message.contains("签名") || message.contains("防盗") ||
                    message.contains("校验失败") ||
                    message.contains("signature") ||
                    message.contains("verify failed") ||
                    message.contains("package name")
                ) {
                    return true
                }
                cause = cause.cause
            }
            return false
        }

        /** jar 下载与缓存：filesDir/jar-spiders/<url摘要>.jar，md5 不符重下。 */
        private fun ensureJar(jarUrl: String, jarMd5: String): File {
            val dir = File(context.filesDir, "jar-spiders").apply { mkdirs() }
            val name = md5Hex(jarUrl.toByteArray(Charsets.UTF_8)) + ".jar"
            val target = File(dir, name)
            // 文件级锁：下载/校验 A jar 不阻塞 B jar 的首调。
            synchronized(lockFor(downloadLocks, target.absolutePath)) {
                if (target.isFile && target.length() > 0 &&
                    (jarMd5.isEmpty() || md5Hex(target) == jarMd5.lowercase())
                ) {
                    return target
                }
                val temp = File(dir, "$name.${Thread.currentThread().id}.tmp")
                try {
                    // 下载中顺带算 md5，不再落盘后整文件重读哈希。
                    val downloadedMd5 = download(jarUrl, temp)
                    if (jarMd5.isNotEmpty() &&
                        downloadedMd5 != jarMd5.lowercase()
                    ) {
                        throw IllegalStateException(
                            "spider jar md5 校验不通过，已丢弃下载文件",
                        )
                    }
                    if (target.exists()) {
                        target.setWritable(true)
                        target.delete()
                    }
                    if (!temp.renameTo(target)) {
                        temp.copyTo(target, overwrite = true)
                        temp.delete()
                    }
                    target.setReadOnly()
                    // 回填 md5 缓存：同 mtime/len 的下次校验免哈希。
                    md5Cache[target.absolutePath] = Md5Entry(
                        target.lastModified(), target.length(), downloadedMd5,
                    )
                    return target
                } catch (error: Throwable) {
                    temp.delete()
                    throw error
                }
            }
        }

        /** 下载 jar 到 target，返回内容 md5（边下边算）。 */
        private fun download(address: String, target: File): String {
            var url = URL(address)
            var redirects = 0
            while (true) {
                val connection = url.openConnection() as HttpURLConnection
                connection.connectTimeout = 15_000
                connection.readTimeout = 30_000
                connection.instanceFollowRedirects = false
                connection.setRequestProperty(
                    "User-Agent",
                    "Mozilla/5.0 (Linux; Android) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36",
                )
                var keepAlive = false
                try {
                    val code = connection.responseCode
                    if (code in 300..399) {
                        val location = connection.getHeaderField("Location")
                            ?: throw IllegalStateException("spider jar 下载重定向无地址")
                        if (++redirects > 5) {
                            throw IllegalStateException("spider jar 下载重定向过多")
                        }
                        url = URL(url, location)
                        continue
                    }
                    if (code != HttpURLConnection.HTTP_OK) {
                        throw IllegalStateException("spider jar 下载失败（HTTP $code）")
                    }
                    if (connection.contentLengthLong > MAX_JAR_BYTES) {
                        throw IllegalStateException("spider jar 过大（上限 64MB）")
                    }
                    val digest = MessageDigest.getInstance("MD5")
                    connection.inputStream.use { input ->
                        BufferedOutputStream(FileOutputStream(target)).use { output ->
                            val buffer = ByteArray(64 * 1024)
                            var total = 0L
                            while (true) {
                                val read = input.read(buffer)
                                if (read < 0) break
                                total += read
                                if (total > MAX_JAR_BYTES) {
                                    throw IllegalStateException("spider jar 过大（上限 64MB）")
                                }
                                digest.update(buffer, 0, read)
                                output.write(buffer, 0, read)
                            }
                        }
                    }
                    if (target.length() == 0L) {
                        throw IllegalStateException("spider jar 下载为空")
                    }
                    // 响应体读尽：不 disconnect，连接回池复用
                    // keep-alive（同 host 后续 jar 下载免建连）。
                    keepAlive = true
                    return digest.digest()
                        .joinToString("") { "%02x".format(it) }
                } finally {
                    if (!keepAlive) connection.disconnect()
                }
            }
        }

        private fun md5Hex(file: File): String {
            val modified = file.lastModified()
            val length = file.length()
            md5Cache[file.absolutePath]?.let { entry ->
                if (entry.modified == modified && entry.length == length) {
                    return entry.md5
                }
            }
            val digest = MessageDigest.getInstance("MD5")
            file.inputStream().use { input ->
                val buffer = ByteArray(64 * 1024)
                while (true) {
                    val read = input.read(buffer)
                    if (read < 0) break
                    digest.update(buffer, 0, read)
                }
            }
            val md5 = digest.digest().joinToString("") { "%02x".format(it) }
            md5Cache[file.absolutePath] = Md5Entry(modified, length, md5)
            return md5
        }

        private fun md5Hex(bytes: ByteArray): String =
            MessageDigest.getInstance("MD5").digest(bytes)
                .joinToString("") { "%02x".format(it) }

        private fun friendly(error: Throwable): String {
            val cause = (error as? InvocationTargetException)?.targetException ?: error
            val detail = cause.message?.takeIf { it.isNotBlank() }
                ?: cause.javaClass.simpleName
            if (looksAntiTamper(cause)) {
                return "JAR 爬虫带签名/防盗校验，无法在本应用运行（不做绕过）：$detail"
            }
            return when (cause) {
                is OutOfMemoryError ->
                    "JAR 爬虫内存不足，已隔离该实例，请重试或换源"
                is NoClassDefFoundError ->
                    "JAR 爬虫缺少依赖类（$detail），该 jar 可能依赖 TVBox 应用本体，无法在本应用运行"
                is ClassNotFoundException ->
                    "JAR 爬虫类加载失败（$detail）"
                else -> "JAR 爬虫执行失败：$detail"
            }
        }

        companion object {
            // 与 Go 侧 jarErrorPrefix 一致。
            const val ERROR_PREFIX = "\u0001JAR_ERROR\u0001"
            private const val MAX_JAR_BYTES = 64L * 1024 * 1024
            // 与 Go 侧 jarMaxResultBytes(8MB) 对齐的字符上限：
            // 结果要在 Kotlin/HTTP/Go/JS 间多份拷贝，16M 字符
            // 的尖峰在低端机足以触发 OOM/LMK 闪退。
            private const val MAX_RESULT_CHARS = 8 * 1024 * 1024
            private const val MAX_INSTANCES = 12
            // 先于 Go 侧 jarCallTimeout(55 秒) 触发隔离。
            private const val INVOKE_TIMEOUT_MS = 52_000L
            private const val INIT_FAILURE_TTL_MS = 60_000L
            private val PROXY_URL = Regex("proxy://([^\"'\\s\\\\]+)")
        }
    }
}
