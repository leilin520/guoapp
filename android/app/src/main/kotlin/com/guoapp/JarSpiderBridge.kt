package com.guoapp

import android.content.Context
import android.util.Log
import dalvik.system.DexClassLoader
import java.io.File
import java.io.FileOutputStream
import java.lang.reflect.InvocationTargetException
import java.io.BufferedInputStream
import java.net.HttpURLConnection
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.URL
import java.util.UUID
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap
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

    @JvmStatic
    private external fun nativeRegister(handler: Handler): Int

    @Volatile
    private var handler: Handler? = null

    @Volatile
    private var serverSocket: ServerSocket? = null

    @Volatile
    private var serverToken: String = ""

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
    fun register(context: Context) {
        val current = handler ?: Handler(context.applicationContext).also {
            handler = it
        }
        startServer(current)
        try {
            System.loadLibrary("duanju_core")
            val code = nativeRegister(current)
            if (code != 0) Log.w(TAG, "nativeRegister failed: $code")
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
                        Thread { serve(client, current) }.apply {
                            isDaemon = true
                            start()
                        }
                    } catch (error: Throwable) {
                        if (!socket.isClosed) Log.w(TAG, "jar server accept", error)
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
            var contentLength = 0
            var token = ""
            for (line in header.toString().split("\r\n")) {
                val colon = line.indexOf(':')
                if (colon <= 0) continue
                val name = line.substring(0, colon).trim().lowercase()
                val value = line.substring(colon + 1).trim()
                if (name == "content-length") {
                    contentLength = value.toIntOrNull() ?: 0
                } else if (name == "x-jar-token") {
                    token = value
                }
            }
            if (token != serverToken || contentLength !in 1..1_048_576) {
                respond(socket, 403, "forbidden")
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
            respond(socket, 200, result)
        }
    }

    private fun respond(socket: Socket, code: Int, body: String) {
        val bytes = body.toByteArray(Charsets.UTF_8)
        val head = "HTTP/1.1 $code OK\r\n" +
            "Content-Type: text/plain; charset=utf-8\r\n" +
            "Content-Length: ${bytes.size}\r\n" +
            "Connection: close\r\n\r\n"
        socket.getOutputStream().apply {
            write(head.toByteArray(Charsets.US_ASCII))
            write(bytes)
            flush()
        }
    }

    class Handler(private val context: Context) {
        private val loaders = ConcurrentHashMap<String, ClassLoader>()
        private val instances = ConcurrentHashMap<String, Any>()
        private val downloadLock = Any()

        /** Go 线程调用，必须同步返回。 */
        fun jarCall(requestJson: String): String {
            return try {
                val request = JSONObject(requestJson)
                val jarUrl = request.optString("jar")
                val jarMd5 = request.optString("md5")
                val className = request.optString("className")
                val extend = request.optString("extend")
                val method = request.optString("method")
                val moduleId = request.optString("moduleId")
                val args = request.optJSONArray("args") ?: JSONArray()
                val spider = spiderInstance(moduleId, jarUrl, jarMd5, className, extend)
                val result = synchronized(spider) { invoke(spider, method, args) }
                result?.toString()?.takeIf { it.isNotBlank() } ?: "{}"
            } catch (error: Throwable) {
                ERROR_PREFIX + friendly(error)
            }
        }

        private fun spiderInstance(
            moduleId: String,
            jarUrl: String,
            jarMd5: String,
            className: String,
            extend: String,
        ): Any {
            val key = "$moduleId|$jarUrl|$className|$extend"
            instances[key]?.let { return it }
            val jarFile = ensureJar(jarUrl, jarMd5)
            val loader = classLoader(jarFile)
            val clazz = loadSpiderClass(loader, className)
            val instance = clazz.getDeclaredConstructor().apply {
                isAccessible = true
            }.newInstance()
            initSpider(instance, extend)
            instances[key] = instance
            return instance
        }

        private fun loadSpiderClass(loader: ClassLoader, className: String): Class<*> {
            val candidates = linkedSetOf<String>()
            if (className.contains('.')) candidates.add(className)
            candidates.add("com.github.catvod.spider.$className")
            candidates.add(className)
            var lastError: Throwable? = null
            for (candidate in candidates) {
                try {
                    return Class.forName(candidate, true, loader)
                } catch (error: Throwable) {
                    lastError = error
                }
            }
            throw IllegalStateException(
                "spider jar 里找不到爬虫类 $className（已试 ${candidates.joinToString()}）",
                lastError,
            )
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

        /** 沿继承链找方法（Spider 基类方法多在父类声明）。 */
        private fun findMethod(
            clazz: Class<*>,
            name: String,
            types: Array<Class<*>>,
        ): java.lang.reflect.Method? {
            var current: Class<*>? = clazz
            while (current != null) {
                try {
                    return current.getDeclaredMethod(name, *types)
                } catch (_: NoSuchMethodException) {
                    current = current.superclass
                }
            }
            return null
        }

        private fun classLoader(jarFile: File): ClassLoader {
            val key = "${jarFile.absolutePath}|${jarFile.length()}|${jarFile.lastModified()}"
            loaders[key]?.let { return it }
            val optimized = File(context.codeCacheDir, "jar-dex").apply { mkdirs() }
            // Android 14+ 要求动态加载的 dex 文件只读，否则抛异常。
            jarFile.setReadOnly()
            val loader = DexClassLoader(
                jarFile.absolutePath,
                optimized.absolutePath,
                null,
                context.classLoader,
            )
            loaders[key] = loader
            return loader
        }

        /** jar 下载与缓存：filesDir/jar-spiders/<url摘要>.jar，md5 不符重下。 */
        private fun ensureJar(jarUrl: String, jarMd5: String): File {
            val dir = File(context.filesDir, "jar-spiders").apply { mkdirs() }
            val name = md5Hex(jarUrl.toByteArray(Charsets.UTF_8)) + ".jar"
            val target = File(dir, name)
            synchronized(downloadLock) {
                if (target.isFile && target.length() > 0 &&
                    (jarMd5.isEmpty() || md5Hex(target) == jarMd5.lowercase())
                ) {
                    return target
                }
                val temp = File(dir, "$name.tmp")
                download(jarUrl, temp)
                if (jarMd5.isNotEmpty() && md5Hex(temp) != jarMd5.lowercase()) {
                    temp.delete()
                    throw IllegalStateException("spider jar md5 校验不通过，已丢弃下载文件")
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
                return target
            }
        }

        private fun download(address: String, target: File) {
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
                    connection.inputStream.use { input ->
                        FileOutputStream(target).use { output ->
                            val buffer = ByteArray(64 * 1024)
                            var total = 0L
                            while (true) {
                                val read = input.read(buffer)
                                if (read < 0) break
                                total += read
                                if (total > MAX_JAR_BYTES) {
                                    throw IllegalStateException("spider jar 过大（上限 64MB）")
                                }
                                output.write(buffer, 0, read)
                            }
                        }
                    }
                    if (target.length() == 0L) {
                        throw IllegalStateException("spider jar 下载为空")
                    }
                    return
                } finally {
                    connection.disconnect()
                }
            }
        }

        private fun md5Hex(file: File): String {
            val digest = MessageDigest.getInstance("MD5")
            file.inputStream().use { input ->
                val buffer = ByteArray(64 * 1024)
                while (true) {
                    val read = input.read(buffer)
                    if (read < 0) break
                    digest.update(buffer, 0, read)
                }
            }
            return digest.digest().joinToString("") { "%02x".format(it) }
        }

        private fun md5Hex(bytes: ByteArray): String =
            MessageDigest.getInstance("MD5").digest(bytes)
                .joinToString("") { "%02x".format(it) }

        private fun friendly(error: Throwable): String {
            val cause = (error as? InvocationTargetException)?.targetException ?: error
            val detail = cause.message?.takeIf { it.isNotBlank() }
                ?: cause.javaClass.simpleName
            return when (cause) {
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
        }
    }
}
