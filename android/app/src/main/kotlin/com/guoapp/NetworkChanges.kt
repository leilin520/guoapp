package com.guoapp

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.ProxyInfo
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * 切网监听（通道 duanju/network_changes，全平台同名同约定）。
 *
 * Dart -> 原生：
 *   hasDefaultNetwork() -> Boolean
 *   snapshot() -> Map（同下方事件载荷，reason="snapshot"）
 * 原生 -> Dart：
 *   networkChanged(Map)：
 *     hasDefaultNetwork: Boolean  当前是否有默认网络
 *     reason: String              available/lost/capabilities/
 *                                 linkProperties/proxy/foreground
 *     timestampMs: Long
 *     resumed: Boolean            是否为回前台补发
 *     networkId: String?          默认网络标识（不透明，仅比对变化）
 *     transports: List<String>    wifi/cellular/ethernet/vpn/other
 *     proxy: String               默认网络代理 http://host:port，无则 ""
 *
 * 行为：ConnectivityManager 默认网络回调 + ACTION_PROXY_CHANGE
 * 广播，250ms 防抖合并；快照（网络 id+传输类型+代理+有无默认
 * 网络）未变不重复通知。后台期间不发事件，只记待补发；回前台
 * 若快照与上次已发不同，补发一次（resumed=true）。
 */
class NetworkChanges(
    context: Context,
    messenger: BinaryMessenger,
) {
    private val appContext = context.applicationContext
    private val channel = MethodChannel(messenger, CHANNEL_NAME)
    private val mainHandler = Handler(Looper.getMainLooper())
    private val connectivity =
        appContext.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager

    private var foreground = true
    private var disposed = false
    private var pendingReason: String? = null
    private var lastEmittedKey: String? = null
    private var lastReason: String = "available"

    private val debounceRunnable = Runnable { flush(resumed = false) }

    private val networkCallback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) = schedule("available")
        override fun onLost(network: Network) = schedule("lost")
        override fun onCapabilitiesChanged(
            network: Network,
            networkCapabilities: NetworkCapabilities,
        ) = schedule("capabilities")

        override fun onLinkPropertiesChanged(
            network: Network,
            linkProperties: android.net.LinkProperties,
        ) = schedule("linkProperties")
    }

    private val proxyReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (intent.action == ACTION_PROXY_CHANGE) schedule("proxy")
        }
    }

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "hasDefaultNetwork" -> result.success(hasDefaultNetwork())
                "snapshot" -> result.success(snapshot("snapshot", resumed = false))
                else -> result.notImplemented()
            }
        }
        // 基线快照：启动时不主动发事件，Dart 需要时查 hasDefaultNetwork。
        lastEmittedKey = snapshotKey()
        runCatching { connectivity?.registerDefaultNetworkCallback(networkCallback) }
        runCatching {
            val filter = IntentFilter(ACTION_PROXY_CHANGE)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                // 系统代理广播；EXPORTED 才能收到系统发送的广播，
                // 伪造广播至多触发一次快照比对，无副作用。
                appContext.registerReceiver(
                    proxyReceiver,
                    filter,
                    Context.RECEIVER_EXPORTED,
                )
            } else {
                @Suppress("UnspecifiedRegisterReceiverFlag")
                appContext.registerReceiver(proxyReceiver, filter)
            }
        }
    }

    fun hasDefaultNetwork(): Boolean = connectivity?.activeNetwork != null

    /** Activity onResume 调用：回前台补发后台期间积压的变化。 */
    fun onForeground() {
        if (disposed) return
        foreground = true
        val reason = pendingReason
        pendingReason = null
        if (reason != null) {
            lastReason = reason
            flush(resumed = true)
        }
    }

    /** Activity onPause 调用：后台暂停发事件，只记待补发。 */
    fun onBackground() {
        foreground = false
        // 防抖窗口内切后台：摘掉防抖的同时记待补发，否则
        // onForeground 无 pending 可补、事件永久丢失。
        // flush 自带 snapshotKey 去重，无变化时不发。
        if (pendingReason == null) pendingReason = lastReason
        mainHandler.removeCallbacks(debounceRunnable)
    }

    fun dispose() {
        if (disposed) return
        disposed = true
        mainHandler.removeCallbacks(debounceRunnable)
        channel.setMethodCallHandler(null)
        runCatching { connectivity?.unregisterNetworkCallback(networkCallback) }
        runCatching { appContext.unregisterReceiver(proxyReceiver) }
    }

    private fun schedule(reason: String) {
        if (disposed) return
        lastReason = reason
        if (!foreground) {
            pendingReason = reason
            return
        }
        // 250ms 防抖：切网瞬间 available/lost/capabilities 会连发，
        // 合并成一次以最终快照为准的通知。
        mainHandler.removeCallbacks(debounceRunnable)
        mainHandler.postDelayed(debounceRunnable, DEBOUNCE_MS)
    }

    private fun flush(resumed: Boolean) {
        if (disposed) return
        if (!foreground && !resumed) {
            pendingReason = lastReason
            return
        }
        val key = snapshotKey()
        if (key == lastEmittedKey) return
        lastEmittedKey = key
        channel.invokeMethod(
            "networkChanged",
            snapshot(if (resumed) "foreground" else lastReason, resumed),
        )
    }

    private fun transports(): List<String> {
        val manager = connectivity ?: return emptyList()
        val network = manager.activeNetwork ?: return emptyList()
        val capabilities = manager.getNetworkCapabilities(network) ?: return emptyList()
        val result = mutableListOf<String>()
        if (capabilities.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) result.add("wifi")
        if (capabilities.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)) {
            result.add("cellular")
        }
        if (capabilities.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)) {
            result.add("ethernet")
        }
        if (capabilities.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) result.add("vpn")
        if (result.isEmpty()) result.add("other")
        return result
    }

    private fun proxyAddress(proxy: ProxyInfo?): String {
        val host = proxy?.host.orEmpty()
        val port = proxy?.port ?: 0
        if (host.isEmpty() || port <= 0) return ""
        return "http://${if (host.contains(':')) "[$host]" else host}:$port"
    }

    private fun snapshotKey(): String {
        val network = connectivity?.activeNetwork
        return listOf(
            if (network != null) "1" else "0",
            network?.toString().orEmpty(),
            transports().joinToString(","),
            proxyAddress(connectivity?.defaultProxy),
        ).joinToString("|")
    }

    private fun snapshot(reason: String, resumed: Boolean): Map<String, Any?> = mapOf(
        "hasDefaultNetwork" to hasDefaultNetwork(),
        "reason" to reason,
        "timestampMs" to System.currentTimeMillis(),
        "resumed" to resumed,
        "networkId" to connectivity?.activeNetwork?.toString(),
        "transports" to transports(),
        "proxy" to proxyAddress(connectivity?.defaultProxy),
    )

    companion object {
        const val CHANNEL_NAME = "duanju/network_changes"
        private const val DEBOUNCE_MS = 250L
        // Intent 无此常量（在 android.net.Proxy 且为隐藏 API），用广播 action 字面量。
        private const val ACTION_PROXY_CHANGE = "android.intent.action.PROXY_CHANGE"
    }
}
