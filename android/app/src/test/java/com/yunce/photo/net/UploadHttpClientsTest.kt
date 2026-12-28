package com.yunce.photo.net

import com.yunce.photo.model.UploadParallelism
import okhttp3.Call
import okhttp3.Callback
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.IOException
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

class UploadHttpClientsTest {
    @Test
    fun queuedConfirmationsLeaveAllTransfersAndSessionsAvailable() {
        val limit = UploadParallelism.MAXIMUM
        val backlog = 6
        val release = CountDownLatch(1)
        val finished = CountDownLatch(3 * limit + backlog)
        val failure = AtomicReference<IOException?>()
        // 用拦截器模拟同一台电脑迟迟未响应，实际走 OkHttp 的异步调度，不需要联网。
        val base = OkHttpClient.Builder().addInterceptor { chain ->
            release.await()
            Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1)
                .code(200).message("OK").body("{}".toResponseBody()).build()
        }.build()
        val clients = UploadHttpClients(base)
        val callback = object : Callback {
            override fun onFailure(call: Call, e: IOException) {
                failure.compareAndSet(null, e)
                finished.countDown()
            }

            override fun onResponse(call: Call, response: Response) {
                response.close()
                finished.countDown()
            }
        }
        val request = Request.Builder().url("http://127.0.0.1/v1/uploads").build()
        val groups = listOf(clients.confirmations to backlog, clients.transfers to 0, clients.sessions to 0)
        try {
            for ((client, queued) in groups) {
                repeat(limit + queued) { client.newCall(request).enqueue(callback) }
            }
            for ((client, queued) in groups) {
                assertSame(base.connectionPool, client.connectionPool)
                assertEquals(limit, client.dispatcher.runningCallsCount())
                assertEquals(queued, client.dispatcher.queuedCallsCount())
            }
        } finally {
            release.countDown()
            val drained = finished.await(10, TimeUnit.SECONDS)
            groups.forEach { (client, _) -> client.dispatcher.executorService.shutdown() }
            assertTrue(drained)
        }
        assertNull(failure.get())
    }
}
