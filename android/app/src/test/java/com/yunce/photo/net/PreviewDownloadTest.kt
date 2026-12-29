package com.yunce.photo.net

import com.yunce.photo.model.ApiException
import com.yunce.photo.model.UploadDevice
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import okhttp3.Call
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.net.InetAddress
import java.net.ServerSocket
import java.net.SocketException
import java.util.concurrent.atomic.AtomicReference

class PreviewDownloadTest {
    @get:Rule val cache = TemporaryFolder()
    private val client = ApiClient(UploadDevice("test-device", "测试手机"))

    @Test
    fun disconnectBeforeHeadersRetriesAndCachesSuccess() {
        val requests = serve("", response("abcdef")) { url, file ->
            repeat(2) {
                assertEquals("abcdef", client.download(url, file, {}).readText())
            }
        }
        assertEquals(2, requests.size)
    }

    @Test
    fun truncatedBodyResumesAtVerifiedOffset() {
        val requests = serve(response("abc", length = 6), response("def", range = "bytes 3-5/6")) { url, file ->
            assertEquals("abcdef", client.download(url, file, {}).readText())
        }
        assertEquals(2, requests.size)
        assertEquals("bytes=3-", requests[1]["range"])
        assertEquals("\"v1\"", requests[1]["if-range"])
    }

    @Test
    fun fullResponseToRangeReplacesPartialFile() {
        val requests = serve(response("abc", length = 6), response("uvwxyz", tag = "v2")) { url, file ->
            assertEquals("uvwxyz", client.download(url, file, {}).readText())
        }
        assertEquals("bytes=3-", requests[1]["range"])
    }

    @Test
    fun changedVersionRequiresFreshDownload() {
        val requests = serve(
            response("abc", length = 6),
            response("xyz", range = "bytes 3-5/6", tag = "v2"),
            response("uvwxyz", tag = "v2"),
        ) { url, file ->
            assertEquals("uvwxyz", client.download(url, file, {}).readText())
        }
        assertEquals(3, requests.size)
        assertEquals(null, requests.last()["range"])
        assertEquals(null, requests.last()["if-range"])
    }

    @Test
    fun cancelledPreviewDoesNotRetryOrCache() {
        val requests = serve(response("abc", length = 6)) { url, file ->
            val active = AtomicReference<Call?>()
            val error = runCatching {
                client.download(url, file, { active.get()?.cancel() }, active)
            }.exceptionOrNull()
            assertTrue(error is CancellationException)
            assertEquals(null, active.get())
            assertTrue(cache.root.listFiles()!!.isEmpty())
        }
        assertEquals(1, requests.size)
    }

    @Test
    fun missingFileDoesNotRetry() {
        val requests = serve("HTTP/1.1 404 Not Found\r\nConnection: close\r\nContent-Length: 0\r\n\r\n") { url, file ->
            val error = runCatching { client.download(url, file, {}) }.exceptionOrNull()
            assertTrue(error is ApiException.Server && error.status == 404)
            assertTrue(cache.root.listFiles()!!.isEmpty())
        }
        assertEquals(1, requests.size)
    }

    @Test
    fun wrongRangeNeverGetsSplicedIntoCache() {
        assertIncomplete(response("abc", length = 6), response("xyz", range = "bytes 2-4/6"))
    }

    @Test
    fun repeatedTruncationStopsAndCleansUp() {
        assertIncomplete(response("abc", length = 6))
    }

    private fun assertIncomplete(vararg replies: String) {
        val requests = serve(*replies) { url, file ->
            val error = runCatching { client.download(url, file, {}) }.exceptionOrNull()
            assertTrue("Expected download failure, got $error", error is ApiException.Transport && error.retryable)
            assertTrue(error?.message.orEmpty().contains("下载中断"))
            assertTrue(cache.root.listFiles()!!.isEmpty())
        }
        assertTrue("Unexpected request count: " + requests.size, requests.size in 2..3)
    }

    private fun response(body: String, length: Int = body.length, range: String? = null, tag: String = "v1") =
        buildString {
            val status = if (range == null) "200 OK" else "206 Partial Content"
            append("HTTP/1.1 $status\r\nConnection: close\r\nContent-Length: $length\r\n")
            append("Accept-Ranges: bytes\r\nETag: \"$tag\"\r\n")
            if (range != null) append("Content-Range: $range\r\n")
            append("\r\n$body")
        }

    // 读完请求后按脚本发出原始字节并断开。最后一个响应可重复，方便检查重试上限。
    private fun serve(
        vararg replies: String,
        checkDownload: suspend (String, File) -> Unit,
    ): List<Map<String, String>> = runBlocking {
        val server = ServerSocket(0, 4, InetAddress.getByName("127.0.0.1"))
        server.soTimeout = 5000
        val requests = mutableListOf<Map<String, String>>()
        val worker = launch(Dispatchers.IO) {
            while (true) {
                val socket = try {
                    server.accept()
                } catch (error: SocketException) {
                    if (server.isClosed) break else throw error
                }
                socket.use {
                    it.soTimeout = 2000
                    val reader = it.getInputStream().bufferedReader()
                    reader.readLine()
                    val headers = generateSequence { reader.readLine() }.takeWhile { line -> line.isNotEmpty() }
                    val reply = replies.getOrElse(requests.size) { replies.last() }
                    requests += headers.associate { line ->
                        line.substringBefore(':').lowercase() to line.substringAfter(':').trim()
                    }
                    it.getOutputStream().write(reply.toByteArray())
                }
            }
        }
        try {
            withTimeout(10_000) {
                val port = server.localPort
                checkDownload("http://127.0.0.1:$port/v1/photos/test/image", File(cache.root, "image.jpg"))
            }
        } finally {
            server.close()
            worker.join()
        }
        requests
    }
}
