package com.yunce.photo.net

import com.yunce.photo.model.ApiException
import java.io.EOFException
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.net.ConnectException
import java.net.SocketException
import java.util.concurrent.atomic.AtomicReference
import kotlin.coroutines.cancellation.CancellationException
import kotlin.coroutines.coroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import okhttp3.Call
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.ResponseBody

private const val MAX_ATTEMPTS = 3

/** 缩略图、照片和实况静图共用。一次下载的重试共用临时文件，只有完整文件才进入缓存。 */
internal suspend fun OkHttpClient.downloadPreview(
    url: String,
    destination: File,
    progress: (Double) -> Unit,
    active: AtomicReference<Call?>?,
): File {
    if (destination.isFile && destination.length() > 0) {
        progress(1.0)
        return destination
    }
    destination.parentFile?.mkdirs()
    val partial = File.createTempFile("download-", ".part", destination.parentFile)
    var expected = -1L
    var etag: String? = null
    try {
        var attempts = 0
        while (true) {
            if (attempts > 0) delay(200L * attempts)
            attempts++
            coroutineContext.ensureActive()
            val offset = partial.length()
            val validator = etag?.takeIf { offset > 0 && offset < expected }
            val request = Request.Builder().url(url).header("Accept-Encoding", "identity")
            if (validator != null) {
                request.header("Range", "bytes=$offset-").header("If-Range", validator)
            }
            val call = newCall(request.build())
            active?.set(call)
            try {
                coroutineContext.ensureActive()
                call.execute().use { response ->
                    val body = response.body ?: throw ApiException.Decoding()
                    val length = body.contentLength()
                    val append = response.code == 206
                    when {
                        response.code == 200 -> {
                            // 首次请求或服务器忽略了 Range，必须从头覆盖。
                            expected = length
                            etag = response.header("ETag")?.takeIf { it.startsWith('"') && it.endsWith('"') }
                        }
                        append -> {
                            val range = "bytes $offset-${expected - 1}/$expected"
                            if (validator == null || response.header("ETag") != validator ||
                                response.header("Content-Range") != range || (length >= 0 && length != expected - offset)
                            ) {
                                etag = null
                                throw EOFException("续传内容不匹配")
                            }
                        }
                        response.code == 416 && validator != null -> {
                            etag = null
                            throw EOFException("续传范围已失效")
                        }
                        else -> throw ApiException.Server(response.code, ApiException.explain(body.string(), response.code))
                    }
                    body.writePreview(partial, if (append) offset else 0L, expected, call, progress)
                }
                coroutineContext.ensureActive()
                if (call.isCanceled()) throw CancellationException()
                if (!partial.renameTo(destination)) throw IOException("无法保存缓存")
                progress(1.0)
                return destination
            } catch (error: IOException) {
                coroutineContext.ensureActive()
                if (call.isCanceled()) throw CancellationException()
                // OkHttp 在响应头和正文提前结束时分别抛出 IOException 和 ProtocolException。
                val interrupted = error is EOFException ||
                    error.message.orEmpty().contains("unexpected end of stream", ignoreCase = true) ||
                    (error is SocketException && error !is ConnectException)
                if (!interrupted) throw error
                if (attempts >= MAX_ATTEMPTS) throw ApiException.Transport("下载中断，请检查网络后重试", true)
            } finally {
                active?.compareAndSet(call, null)
            }
        }
    } finally {
        partial.delete()
    }
}

private suspend fun ResponseBody.writePreview(
    partial: File,
    offset: Long,
    expected: Long,
    call: Call,
    progress: (Double) -> Unit,
) {
    val input = byteStream()
    val buffer = ByteArray(256 * 1024)
    var received = offset
    var lastReport = 0L
    FileOutputStream(partial, offset > 0).use { output ->
        while (true) {
            coroutineContext.ensureActive()
            if (call.isCanceled()) throw CancellationException()
            val count = input.read(buffer)
            if (count < 0) break
            output.write(buffer, 0, count)
            received += count
            val now = System.currentTimeMillis()
            if (expected > 0 && received < expected && now - lastReport >= 100L) {
                lastReport = now
                progress(received.toDouble() / expected)
            }
        }
    }
    if (received == 0L || (expected >= 0 && received != expected)) throw EOFException("下载不完整")
}
