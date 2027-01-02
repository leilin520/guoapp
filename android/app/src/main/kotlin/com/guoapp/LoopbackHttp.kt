package com.guoapp

import android.net.Uri
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.TransferListener
import androidx.media3.datasource.okhttp.OkHttpDataSource
import java.io.IOException
import java.net.Proxy
import java.net.ProxySelector
import java.net.SocketAddress
import java.net.URI
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import okhttp3.Call
import okhttp3.OkHttpClient
import okhttp3.Request

/**
 * 回环 mp4 的 OkHttp 数据源路由。
 *
 * 本地代理/转封装服务把 mp4 暴露在 http://127.0.0.1:<port>/...mp4 上，
 * 这类请求绝不能走系统/VPN 代理（代理拿不到本机回环，Nextin 等场景
 * 会直接失败），所以 OkHttpClient 固定 [Proxy.NO_PROXY]。
 *
 * 只在 Android 14+ 且非低内存设备启用：低端盒子多一个 OkHttp 连接池
 * 与线程的常驻开销不划算，旧系统上 DefaultHttpDataSource 的回环
 * 行为也一直可用。其余 URL（外网、HLS、file/content 等）一律走
 * 原 DefaultDataSource，不改变既有线路行为。
 *
 * OkHttp 打开失败（连接拒绝、非 2xx 等 IOException）时回退
 * DefaultDataSource 用同一 DataSpec 重开；已开始读之后失败不回退
 * （位置已推进，重开会错位），交给上层换线/重试。
 */
@OptIn(UnstableApi::class)
object LoopbackHttp {
    /** Android 14（UPSIDE_DOWN_CAKE）。 */
    const val MIN_SDK_INT = 34

    private val loopbackHosts = setOf("127.0.0.1", "localhost", "::1")

    private val warmedUp = AtomicBoolean(false)

    /**
     * 全局共享的 NO_PROXY 客户端。回环连接便宜且短命，连接池只
     * 保留少量空闲连接，避免低端盒子上常驻 socket。
     */
    val client: OkHttpClient by lazy {
        OkHttpClient.Builder()
            // 按跳分流：回环 host 直连（绝不能走系统/VPN 代理），
            // 重定向到外网时逐跳委托系统默认选择器，避免外网
            // 请求被固定 NO_PROXY 绕过代理策略直连。
            .proxySelector(object : ProxySelector() {
                override fun select(uri: URI): List<Proxy> =
                    if (uri.host in loopbackHosts) {
                        listOf(Proxy.NO_PROXY)
                    } else {
                        ProxySelector.getDefault()?.select(uri) ?: listOf(Proxy.NO_PROXY)
                    }

                override fun connectFailed(
                    uri: URI,
                    sa: SocketAddress,
                    ioe: IOException,
                ) {
                    ProxySelector.getDefault()?.connectFailed(uri, sa, ioe)
                }
            })
            .connectTimeout(15, TimeUnit.SECONDS)
            .readTimeout(20, TimeUnit.SECONDS)
            .writeTimeout(20, TimeUnit.SECONDS)
            .followRedirects(true)
            .followSslRedirects(true)
            .retryOnConnectionFailure(true)
            .build()
    }

    /**
     * 纯函数：URL 是否为回环 http mp4。用 java.net.URI 而非
     * android.net.Uri，方便 JVM 单元测试直接覆盖。
     * 路径判定忽略 query/fragment，扩展名大小写不敏感。
     */
    fun isLoopbackMp4(url: String): Boolean {
        if (url.isEmpty()) return false
        val uri = try {
            URI(url)
        } catch (_: Exception) {
            return false
        }
        if (!"http".equals(uri.scheme, ignoreCase = true)) return false
        val host = uri.host?.lowercase() ?: return false
        if (host !in loopbackHosts) return false
        val path = uri.path ?: return false
        return path.lowercase().endsWith(".mp4")
    }

    /** 设备维度是否允许启用 OkHttp 回环数据源（不含 URL 判定）。 */
    fun isEligibleDevice(sdkInt: Int, lowMemory: Boolean): Boolean =
        sdkInt >= MIN_SDK_INT && !lowMemory

    fun shouldUseOkHttp(sdkInt: Int, lowMemory: Boolean, url: String): Boolean =
        isEligibleDevice(sdkInt, lowMemory) && isLoopbackMp4(url)

    /**
     * 解析 Dart 传入的 androidVideoOutput（auto/standard/compatible）。
     * auto（及缺省/非法值）时按设备字段判定：H726 / 海精灵 S1 这类
     * 硬解在 SurfaceProducer 下出现绿边的机型走 compatible
     * （SurfaceTexture），其余 standard。Dart 侧也可用 deviceInfo
     * 的 brand/model/soc 字段自行判定后传 standard/compatible，
     * 显式值永远优先于这里的 auto 启发式。
     */
    fun resolveAndroidVideoOutput(requested: String?, deviceFields: List<String>): String =
        when (requested?.trim()?.lowercase()) {
            "compatible" -> "compatible"
            "standard" -> "standard"
            else -> if (deviceFields.any { field ->
                    field.contains("h726", ignoreCase = true) ||
                        field.contains("海精灵")
                }
            ) {
                "compatible"
            } else {
                "standard"
            }
        }

    /**
     * 预热：后台线程提前完成 OkHttpClient 构建与 OkHttpDataSource
     * 类加载，避免首个回环 mp4 打开时在加载线程上付类加载/连接池
     * 初始化的延迟。不发任何真实请求（端口未知，也不应探测）。
     * 不符合启用条件的设备直接跳过，不产生常驻开销。
     */
    fun prewarm(eligible: Boolean) {
        if (!eligible) return
        if (!warmedUp.compareAndSet(false, true)) return
        Thread({
            runCatching {
                // 触碰 lazy 客户端完成构建，并加载数据源类。
                client.dispatcher
                client.connectionPool
                Class.forName("androidx.media3.datasource.okhttp.OkHttpDataSource")
            }
        }, "loopback-http-prewarm").apply {
            isDaemon = true
            start()
        }
    }
}

/** 每条线路的请求头快照，供 OkHttp 数据源与 Default 共用同一份。 */
data class LoopbackHeaders(
    val userAgent: String?,
    val properties: Map<String, String>,
)

/**
 * 路由工厂：符合条件的数据规格走 OkHttp，其余走 [defaultFactory]。
 * [headersProvider] 在每次 createDataSource 时取最新快照——
 * applyHeaders 在 open/setNext 前调用，数据源创建时即拿到本条
 * 线路的 UA/Referer/Cookie，不会串到上一条。
 */
@OptIn(UnstableApi::class)
class LoopbackDataSourceFactory(
    private val defaultFactory: DataSource.Factory,
    private val eligible: Boolean,
    private val headersProvider: () -> LoopbackHeaders,
    private val transferListener: TransferListener?,
) : DataSource.Factory {

    override fun createDataSource(): DataSource = LoopbackRoutingDataSource(
        defaultFactory = defaultFactory,
        eligible = eligible,
        headersProvider = headersProvider,
        transferListener = transferListener,
    )
}

/** 捕获 OkHttpDataSource 内部创建的 Call，供 close 时主动取消。 */
private class CapturingCallFactory(
    private val client: OkHttpClient,
) : Call.Factory {
    @Volatile
    private var activeCall: Call? = null

    override fun newCall(request: Request): Call {
        val call = client.newCall(request)
        activeCall = call
        return call
    }

    fun cancelActive() {
        activeCall?.cancel()
    }
}

@OptIn(UnstableApi::class)
private class LoopbackRoutingDataSource(
    private val defaultFactory: DataSource.Factory,
    private val eligible: Boolean,
    private val headersProvider: () -> LoopbackHeaders,
    private val transferListener: TransferListener?,
) : DataSource {

    private val extraTransferListeners = mutableListOf<TransferListener>()
    private var delegate: DataSource? = null
    private var capturingCallFactory: CapturingCallFactory? = null
    private var openedLength: Long = C.LENGTH_UNSET.toLong()
    private var bytesRead: Long = 0L
    private var sawEof: Boolean = false
    private var closed: Boolean = false

    override fun addTransferListener(transferListener: TransferListener) {
        extraTransferListeners.add(transferListener)
        delegate?.addTransferListener(transferListener)
    }

    override fun open(dataSpec: DataSpec): Long {
        check(delegate == null) { "DataSource already open" }
        closed = false
        bytesRead = 0L
        sawEof = false
        openedLength = C.LENGTH_UNSET.toLong()

        if (eligible && LoopbackHttp.isLoopbackMp4(dataSpec.uri.toString())) {
            val capturing = CapturingCallFactory(LoopbackHttp.client)
            capturingCallFactory = capturing
            val headers = headersProvider()
            val okHttpSource = OkHttpDataSource.Factory(capturing).apply {
                headers.userAgent?.takeIf { it.isNotEmpty() }?.let { setUserAgent(it) }
                if (headers.properties.isNotEmpty()) {
                    setDefaultRequestProperties(headers.properties)
                }
                transferListener?.let { setTransferListener(it) }
            }.createDataSource()
            extraTransferListeners.forEach { okHttpSource.addTransferListener(it) }
            try {
                val length = okHttpSource.open(dataSpec)
                delegate = okHttpSource
                openedLength = length
                return length
            } catch (error: IOException) {
                // 打开阶段失败回退 Default 用同一规格重开；先取消
                // OkHttp 的 Call 并关掉半开的数据源，避免连接泄漏。
                capturing.cancelActive()
                runCatching { okHttpSource.close() }
                capturingCallFactory = null
                return openDefault(dataSpec, error)
            }
        }
        return openDefault(dataSpec, null)
    }

    private fun openDefault(dataSpec: DataSpec, suppressed: IOException?): Long {
        val defaultSource = defaultFactory.createDataSource()
        extraTransferListeners.forEach { defaultSource.addTransferListener(it) }
        try {
            val length = defaultSource.open(dataSpec)
            delegate = defaultSource
            openedLength = length
            return length
        } catch (error: IOException) {
            if (suppressed != null) error.addSuppressed(suppressed)
            runCatching { defaultSource.close() }
            throw error
        }
    }

    override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
        val source = delegate ?: throw IOException("DataSource not open")
        val read = source.read(buffer, offset, length)
        if (read == C.RESULT_END_OF_INPUT) {
            sawEof = true
        } else if (read > 0) {
            bytesRead += read.toLong()
        }
        return read
    }

    override fun getUri(): Uri? = delegate?.uri

    override fun getResponseHeaders(): Map<String, List<String>> =
        delegate?.responseHeaders ?: emptyMap()

    override fun close() {
        if (closed) return
        closed = true
        // 未读完就关闭（切集/seek 重开/探测后丢弃）时主动 cancel，
        // 立刻释放回环连接与本地代理的发送协程，而不是等读超时；
        // 已读满（含 EOF）不取消，让连接正常回池复用。
        val fullyRead = sawEof ||
            (openedLength != C.LENGTH_UNSET.toLong() && bytesRead >= openedLength)
        if (!fullyRead) {
            capturingCallFactory?.cancelActive()
        }
        capturingCallFactory = null
        val source = delegate
        delegate = null
        source?.close()
    }
}
