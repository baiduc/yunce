package com.yunce.photo.model

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.withTimeoutOrNull

/** 局域网不一定能访问互联网。用网络变化加速重试，最终以服务器响应为准。 */
internal class UploadNetwork(context: Context) {
    private val manager = context.getSystemService(ConnectivityManager::class.java)
    private val changes = MutableStateFlow(0L)
    val version: Long get() = changes.value
    private val callback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) = retryNow()
    }
    private var watching = false

    fun watch(enabled: Boolean) {
        if (watching == enabled || manager == null) return
        // 注册失败时仍然保留退避重试。
        runCatching {
            if (enabled) manager.registerDefaultNetworkCallback(callback)
            else manager.unregisterNetworkCallback(callback)
            watching = enabled
        }
    }

    fun retryNow() = changes.update { it + 1 }

    suspend fun waitForRetry(since: Long, seconds: Long) {
        withTimeoutOrNull(seconds * 1_000L) { changes.first { it != since } }
    }
}
