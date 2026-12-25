package com.yunce.photo.model

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import kotlinx.coroutines.Job
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.job
import kotlinx.coroutines.withTimeoutOrNull

/** 总览同一时间只请求一页。刷新和切换分类可以取代旧请求，分页不能抢占刷新。 */
internal class LibraryRequests(private val timeoutMillis: Long = 15_000L) {
    enum class Load { Initial, Refresh, More }

    var loading by mutableStateOf<Load?>(null)
        private set
    private var active: Job? = null

    fun cancel() {
        active?.cancel()
        active = null
        loading = null
    }

    suspend fun load(type: Load, request: suspend () -> PhotoPage): PhotoPage? = coroutineScope {
        if (type == Load.More && active != null) return@coroutineScope null
        if (type == Load.Refresh && loading == Load.Refresh) return@coroutineScope null
        val current = coroutineContext.job
        active?.cancel()
        active = current
        loading = type
        try {
            withTimeoutOrNull(timeoutMillis) { request() }
                ?: throw ApiException.Transport("同步超时，请稍后重试", true)
        } finally {
            if (active === current) {
                active = null
                loading = null
            }
        }
    }
}
