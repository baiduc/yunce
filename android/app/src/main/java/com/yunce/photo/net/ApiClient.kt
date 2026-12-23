package com.yunce.photo.net

import com.yunce.photo.model.ApiException
import com.yunce.photo.model.ApiException.UploadSessionMismatch
import com.yunce.photo.model.CloudPhoto
import com.yunce.photo.model.ExportBundle
import com.yunce.photo.model.PhotoPage
import com.yunce.photo.model.UploadLogLine
import com.yunce.photo.model.YunCeFormat
import com.yunce.photo.model.parseCloudPhoto
import com.yunce.photo.model.parsePhotoPage
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.suspendCancellableCoroutine
import okhttp3.Call
import okhttp3.Callback
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okio.BufferedSink
import okio.source
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.IOException
import java.io.RandomAccessFile
import java.net.Proxy
import java.net.ProxySelector
import java.net.SocketAddress
import java.net.URI
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import kotlin.coroutines.cancellation.CancellationException
import kotlin.coroutines.coroutineContext

class MediaCache(private val root: File) {
    fun file(id: String, name: String): File = File(File(root, id), name)

    fun remove(id: String) {
        File(root, id).deleteRecursively()
    }

    fun clear() {
        root.deleteRecursively()
    }

    fun byteCount(): Long {
        if (!root.exists()) return 0
        return root.walkTopDown().filter { it.isFile }.sumOf { it.length() }
    }
}

object ContentDigest {
    suspend fun hex(kind: String, image: File?, video: File?): String {
        val digest = MessageDigest.getInstance("SHA-256")
        digest.update(kind.toByteArray(Charsets.UTF_8))
        digest.update(0.toByte())
        if (image != null) consume(image, digest)
        digest.update(0.toByte())
        if (video != null) consume(video, digest)
        return digest.digest().joinToString("") { "%02x".format(it) }
    }

    private suspend fun consume(file: File, digest: MessageDigest) {
        file.inputStream().use { input ->
            val buffer = ByteArray(1024 * 1024)
            while (true) {
                coroutineContext.ensureActive()
                val read = input.read(buffer)
                if (read < 0) break
                digest.update(buffer, 0, read)
            }
        }
    }
}

private fun OkHttpClient.Builder.directOnLan(): OkHttpClient.Builder = proxySelector(LanProxy)

private object LanProxy : ProxySelector() {
    override fun select(uri: URI?): List<Proxy> {
        if (isLanHost(uri?.host.orEmpty())) return listOf(Proxy.NO_PROXY)
        return try {
            getDefault()?.select(uri) ?: listOf(Proxy.NO_PROXY)
        } catch (_: Exception) {
            listOf(Proxy.NO_PROXY)
        }
    }

    override fun connectFailed(uri: URI?, sa: SocketAddress?, ioe: IOException?) {
        getDefault()?.connectFailed(uri, sa, ioe)
    }
}

private fun isLanHost(host: String): Boolean {
    val name = host.trim().removePrefix("[").substringBefore("]").substringBefore("%")
    if (name.equals("localhost", ignoreCase = true)) return true
    val parts = name.split(".")
    if (parts.size != 4) return false
    val numbers = parts.map { it.toIntOrNull() ?: return false }
    val first = numbers[0]
    val second = numbers[1]
    if (first == 10 || first == 127) return true
    if (first == 192 && second == 168) return true
    if (first == 172 && second in 16..31) return true
    if (first == 169 && second == 254) return true
    return false
}

class ApiClient {
    private val jsonClient = OkHttpClient.Builder()
        .directOnLan()
        .connectTimeout(30, TimeUnit.SECONDS)
        .readTimeout(60, TimeUnit.SECONDS)
        .writeTimeout(60, TimeUnit.SECONDS)
        .callTimeout(60, TimeUnit.SECONDS)
        .build()

    private val probeClient = OkHttpClient.Builder()
        .directOnLan()
        .connectTimeout(2500, TimeUnit.MILLISECONDS)
        .readTimeout(2500, TimeUnit.MILLISECONDS)
        .writeTimeout(2500, TimeUnit.MILLISECONDS)
        .callTimeout(3, TimeUnit.SECONDS)
        .retryOnConnectionFailure(false)
        .build()

    private val transferClient = OkHttpClient.Builder()
        .directOnLan()
        // 为 4 路发送和 4 个额外确认留足连接名额，实际并发由上传队列控制。
        .dispatcher(okhttp3.Dispatcher().apply { maxRequestsPerHost = 8 })
        .connectTimeout(30, TimeUnit.SECONDS)
        .readTimeout(5, TimeUnit.MINUTES)
        .writeTimeout(5, TimeUnit.MINUTES)
        .callTimeout(60, TimeUnit.MINUTES)
        .retryOnConnectionFailure(false)
        .build()

    fun firstReachable(urls: List<String>): String? {
        if (urls.isEmpty()) return null
        val first = probeRound(urls)
        if (first.winner != null || !first.retry) return first.winner
        try {
            Thread.sleep(350)
        } catch (_: InterruptedException) {
            return null
        }
        return probeRound(urls).winner
    }

    fun listPhotos(base: String, kind: String?, before: String?): PhotoPage = attempt {
        val url = httpUrl(base, "v1/photos") {
            addQueryParameter("limit", "40")
            if (kind != null) addQueryParameter("kind", kind)
            if (before != null) addQueryParameter("before", before)
        }
        val body = data(Request.Builder().url(url).get().header("Accept", "application/json").build(), jsonClient)
        parsePhotoPage(JSONObject(body))
    }

    fun delete(photoId: String, base: String) = attempt {
        val request = Request.Builder()
            .url(httpUrl(base, "v1/photos/$photoId"))
            .delete()
            .header("Accept", "application/json")
            .build()
        execute(request, jsonClient).close()
    }

    // 取消任务或后台服务到期时同时中止 HTTP，不能让旧 PUT 继续写入同一会话。
    private suspend fun OkHttpClient.uploadResponse(request: Request): Pair<Int, String> =
        suspendCancellableCoroutine { continuation ->
            val call = newCall(request)
            continuation.invokeOnCancellation { call.cancel() }
            call.enqueue(object : Callback {
                override fun onFailure(call: Call, e: IOException) {
                    continuation.resumeWith(Result.failure(e))
                }

                override fun onResponse(call: Call, response: Response) {
                    continuation.resumeWith(runCatching {
                        response.use { it.code to it.body?.string().orEmpty() }
                    })
                }
            })
        }

    suspend fun storedCopy(bundle: ExportBundle, base: String, digest: String): CloudPhoto? = attempt {
        val objectJson = JSONObject().put("sha256", digest)
        if (bundle.latitude != null && bundle.longitude != null) {
            objectJson.put("latitude", bundle.latitude)
            objectJson.put("longitude", bundle.longitude)
        }
        val request = Request.Builder()
            .url(httpUrl(base, "v1/photos/digest"))
            .post(objectJson.toString().toRequestBody("application/json".toMediaType()))
            .header("Accept", "application/json")
            .build()
        val (status, payload) = jsonClient.uploadResponse(request)
        if (status == 404) return@attempt null
        if (status !in 200..299) {
            throw ApiException.Server(status, ApiException.explain(payload, status))
        }
        parseCloudPhoto(JSONObject(payload))
    }

    fun upload(
        bundle: ExportBundle,
        base: String,
        progress: (sent: Long, expected: Long) -> Unit,
    ): CloudPhoto = attempt {
        val body = multipart(bundle, progress)
        val request = Request.Builder()
            .url(httpUrl(base, "v1/photos"))
            .post(body)
            .header("Accept", "application/json")
            .build()
        val payload = data(request, transferClient)
        parseCloudPhoto(JSONObject(payload))
    }

    fun deleteUpload(sessionId: String, base: String) {
        try {
            val request = Request.Builder()
                .url(httpUrl(base, "v1/uploads/$sessionId"))
                .delete()
                .build()
            jsonClient.newCall(request).execute().close()
        } catch (error: CancellationException) {
            throw error
        } catch (_: Exception) {
        }
    }

    suspend fun uploadResumable(
        sessionId: String,
        bundle: ExportBundle,
        base: String,
        digest: String,
        trace: (String) -> Unit = {},
        beforeSending: suspend (sent: Long, expected: Long) -> Unit,
        beforeConfirming: suspend (total: Long) -> Unit,
        progress: (sent: Long, expected: Long) -> Unit,
    ): CloudPhoto = attempt {
        val sizes = longArrayOf(
            bundle.image?.length() ?: 0L,
            bundle.video?.length() ?: 0L,
            bundle.thumbnail?.length() ?: 0L,
        )
        val files = arrayOf(bundle.image, bundle.video, bundle.thumbnail)
        val roles = arrayOf("image", "video", "thumbnail")
        val total = sizes.sum()
        val opened = try {
            openSession(sessionId, base, sizes, digest)
        } catch (error: ApiException.Server) {
            // 重开应用时，服务器可能仍在归档上次已收齐的文件。
            if (error.savingUpload) beforeConfirming(total)
            throw error
        }
        val at = LongArray(3) { index -> opened[index].coerceIn(0L, sizes[index]) }
        // 确认响应丢失后，只有服务端仍缺字节才需要重新申请上传名额。
        val confirmed = at.sum()
        if (confirmed < total) beforeSending(confirmed, total)
        if (at.any { it > 0L }) {
            trace(
                "接着传：照片 ${YunCeFormat.fileSize(at[0])}，视频 ${YunCeFormat.fileSize(at[1])}，预览 ${YunCeFormat.fileSize(at[2])}",
            )
        }
        for (index in roles.indices) {
            if (at[index] >= sizes[index]) continue
            at[index] = sendRole(sessionId, base, roles[index], files[index], sizes[index], at[index], trace) { offset ->
                at[index] = offset
                progress(at.sum(), total)
            }
        }
        beforeConfirming(total)
        trace("文件已交完，开始等电脑保存")
        val saveStarted = System.nanoTime()
        val photo = finishSession(sessionId, bundle, base)
        trace("电脑保存完成，用了 ${seconds((System.nanoTime() - saveStarted) / 1_000_000)}")
        photo
    }

    private suspend fun openSession(sessionId: String, base: String, sizes: LongArray, digest: String): LongArray {
        val body = JSONObject()
            .put("id", sessionId)
            .put("sha256", digest)
            .put("image", sizes[0])
            .put("video", sizes[1])
            .put("thumbnail", sizes[2])
        val request = Request.Builder()
            .url(httpUrl(base, "v1/uploads"))
            .post(body.toString().toRequestBody("application/json".toMediaType()))
            .header("Accept", "application/json")
            .build()
        val (status, payload) = jsonClient.uploadResponse(request)
        if (status == 409) throw UploadSessionMismatch()
        if (status !in 200..299) {
            throw ApiException.Server(status, ApiException.explain(payload, status))
        }
        val json = JSONObject(payload)
        return longArrayOf(json.getLong("image"), json.getLong("video"), json.getLong("thumbnail"))
    }

    private suspend fun sendRole(
        sessionId: String,
        base: String,
        role: String,
        file: File?,
        size: Long,
        start: Long,
        trace: (String) -> Unit,
        onOffset: (Long) -> Unit,
    ): Long {
        if (file == null || size <= 0L) {
            onOffset(0L)
            return 0L
        }
        var offset = start
        onOffset(offset)
        val label = roleLabel(role)
        while (offset < size) {
            val startAt = offset
            val length = size - startAt
            val end = size - 1
            val from = if (startAt > 0L) "，从 ${YunCeFormat.fileSize(startAt)} 继续" else ""
            trace("开始发送$label ${YunCeFormat.fileSize(length)}$from")
            val bodyDone = AtomicBoolean(false)
            val flushing = AtomicBoolean(false)
            val handedNow = AtomicLong(0L)
            val movedAt = AtomicLong(System.nanoTime())
            val waitStarted = AtomicLong(System.nanoTime())
            val body = object : RequestBody() {
                override fun contentType() = "application/octet-stream".toMediaType()
                override fun contentLength() = length
                override fun writeTo(sink: BufferedSink) {
                    RandomAccessFile(file, "r").use { input ->
                        input.seek(startAt)
                        val buffer = ByteArray(128 * 1024)
                        var left = length
                        var handed = 0L
                        var reported = -1L
                        var pacedAt = 0L
                        while (left > 0) {
                            val count = input.read(buffer, 0, minOf(buffer.size.toLong(), left).toInt())
                            if (count <= 0) break
                            val flushStarted = System.nanoTime()
                            flushing.set(true)
                            sink.write(buffer, 0, count)
                            flushing.set(false)
                            val flushMs = (System.nanoTime() - flushStarted) / 1_000_000
                            left -= count
                            handed += count
                            handedNow.set(handed)
                            movedAt.set(System.nanoTime())
                            if (flushMs >= 1000) {
                                trace("写出 ${YunCeFormat.fileSize(count.toLong())} 用了 ${seconds(flushMs)}，已写出 ${YunCeFormat.fileSize(handed)} / ${YunCeFormat.fileSize(length)}")
                            }
                            val now = System.nanoTime()
                            val due = handed >= length || reported < 0L || now - pacedAt >= 100_000_000L
                            if (due) {
                                reported = handed
                                pacedAt = now
                                onOffset(startAt + handed)
                            }
                        }
                        if (handed != reported) onOffset(startAt + handed)
                    }
                    trace("$label 已写进网络 ${YunCeFormat.fileSize(handedNow.get())} / ${YunCeFormat.fileSize(length)}，开始等电脑回复")
                    bodyDone.set(true)
                    waitStarted.set(System.nanoTime())
                }
            }
            val request = Request.Builder()
                .url(httpUrl(base, "v1/uploads/$sessionId/$role"))
                .put(body)
                .header("Content-Type", "application/octet-stream")
                .header("Content-Range", "bytes $startAt-$end/$size")
                .header("Accept", "application/json")
                .build()
            val waiting = AtomicBoolean(true)
            val watcher = Thread {
                try {
                    while (waiting.get()) {
                        Thread.sleep(3000)
                        if (!waiting.get()) return@Thread
                        val sent = handedNow.get()
                        val idle = (System.nanoTime() - movedAt.get()) / 1_000_000_000
                        if (bodyDone.get()) {
                            val waited = (System.nanoTime() - waitStarted.get()) / 1_000_000_000
                            trace("${label}字节已经交完 ${YunCeFormat.fileSize(sent)} / ${YunCeFormat.fileSize(length)}，进度不动是在等电脑回复，已等 $waited 秒")
                        } else if (flushing.get()) {
                            trace("${label}卡在把数据写进网络：已写出 ${YunCeFormat.fileSize(sent)} / ${YunCeFormat.fileSize(length)}，这次写出已经停了 $idle 秒")
                        } else if (sent == 0L) {
                            trace("${label}还没写出任何字节，已等 $idle 秒")
                        } else {
                            trace("${label}仍在写出：已写出 ${YunCeFormat.fileSize(sent)} / ${YunCeFormat.fileSize(length)}，距上次写出 $idle 秒")
                        }
                    }
                } catch (_: InterruptedException) {
                }
            }
            watcher.isDaemon = true
            watcher.start()
            try {
                val (status, payload) = transferClient.uploadResponse(request)
                val json = runCatching { JSONObject(payload) }.getOrNull()
                val received = json?.optLong("received", -1L) ?: -1L
                if ((status == 409 || status in 200..299) && received >= 0L) {
                    if (received <= offset || received > size) {
                        throw ApiException.Server(status, "偏移对不上")
                    }
                    offset = received
                } else {
                    throw ApiException.Server(status, ApiException.explain(payload, status))
                }
            } finally {
                waiting.set(false)
                watcher.interrupt()
            }
            val replyMs = if (bodyDone.get()) (System.nanoTime() - waitStarted.get()) / 1_000_000 else 0L
            trace("电脑回复$label，等了 ${seconds(replyMs)}，确认收到 ${YunCeFormat.fileSize(offset)}")
            onOffset(offset)
        }
        return offset
    }

    private fun roleLabel(role: String): String = when (role) {
        "image" -> "照片"
        "video" -> "视频"
        "thumbnail" -> "预览"
        else -> role
    }

    private fun seconds(ms: Long): String {
        val whole = ms / 1000
        val tenth = (ms % 1000) / 100
        return if (whole >= 10) "$whole 秒" else "$whole.$tenth 秒"
    }

    private suspend fun finishSession(sessionId: String, bundle: ExportBundle, base: String): CloudPhoto {
        val body = JSONObject()
            .put("kind", bundle.kind.wire)
            .put("width", bundle.width)
            .put("height", bundle.height)
        if (bundle.duration != null) {
            body.put("duration", bundle.duration)
        }
        if (bundle.takenAt != null) body.put("taken_at", YunCeFormat.iso8601(bundle.takenAt))
        if (!bundle.contentId.isNullOrEmpty()) body.put("content_id", bundle.contentId)
        if (bundle.imageFilename != null) body.put("image_filename", bundle.imageFilename)
        if (bundle.videoFilename != null) body.put("video_filename", bundle.videoFilename)
        if (bundle.imageType != null) body.put("image_type", bundle.imageType)
        if (bundle.videoType != null) body.put("video_type", bundle.videoType)
        if (bundle.latitude != null && bundle.longitude != null) {
            body.put("latitude", bundle.latitude)
            body.put("longitude", bundle.longitude)
        }
        val request = Request.Builder()
            .url(httpUrl(base, "v1/uploads/$sessionId/complete"))
            .post(body.toString().toRequestBody("application/json".toMediaType()))
            .header("Accept", "application/json")
            .build()
        val (status, payload) = transferClient.uploadResponse(request)
        if (status !in 200..299) {
            val message = ApiException.explain(payload, status)
            if (status == 409 && message.contains("校验失败")) throw UploadSessionMismatch()
            throw ApiException.Server(status, message)
        }
        return parseCloudPhoto(JSONObject(payload))
    }

    fun submitLogs(base: String, lines: List<UploadLogLine>) {
        val array = JSONArray()
        for (line in lines.take(800)) {
            val message = line.message.trim()
            if (message.isEmpty()) continue
            array.put(
                JSONObject()
                    .put("time", YunCeFormat.iso8601(line.time))
                    .put("message", message.take(1000)),
            )
        }
        if (array.length() == 0) return
        val body = JSONObject().put("platform", "android").put("lines", array)
        val request = Request.Builder()
            .url(httpUrl(base, "v1/logs"))
            .post(body.toString().toRequestBody("application/json".toMediaType()))
            .header("Accept", "application/json")
            .build()
        data(request, jsonClient)
    }

    fun download(
        url: String,
        destination: File,
        progress: (Double) -> Unit,
        active: AtomicReference<Call?>? = null,
    ): File = attempt {
        if (destination.isFile && destination.length() > 0) {
            progress(1.0)
            return destination
        }
        destination.parentFile?.mkdirs()
        val request = Request.Builder().url(url).get().header("Accept", "application/json").build()
        val call = transferClient.newCall(request)
        active?.set(call)
        try {
            if (call.isCanceled()) throw CancellationException()
            call.execute().use { response ->
                val payload = response.body ?: throw ApiException.Decoding()
                if (response.code !in 200..299) {
                    val text = payload.string()
                    throw ApiException.Server(response.code, ApiException.explain(text, response.code))
                }
                val total = payload.contentLength()
                val partial = File.createTempFile("download-", ".part", destination.parentFile)
                try {
                    partial.outputStream().use { output ->
                        val source = payload.byteStream()
                        val buffer = ByteArray(256 * 1024)
                        var sent = 0L
                        var lastReport = 0L
                        while (true) {
                            if (call.isCanceled()) throw CancellationException()
                            val read = source.read(buffer)
                            if (read < 0) break
                            output.write(buffer, 0, read)
                            sent += read
                            if (total > 0) {
                                val now = System.currentTimeMillis()
                                if (now - lastReport >= 100L) {
                                    lastReport = now
                                    progress((sent.toDouble() / total).coerceIn(0.0, 1.0))
                                }
                            }
                        }
                    }
                    if (call.isCanceled()) throw CancellationException()
                    if (partial.length() == 0L || total >= 0 && partial.length() != total) {
                        throw IOException("下载不完整，请重试")
                    }
                    if (!partial.renameTo(destination)) throw IOException("无法保存缓存")
                } finally {
                    partial.delete()
                }
                progress(1.0)
                return destination
            }
        } finally {
            active?.compareAndSet(call, null)
        }
    }

    private inline fun <T> attempt(block: () -> T): T {
        try {
            return block()
        } catch (error: ApiException) {
            throw error
        } catch (error: CancellationException) {
            throw error
        } catch (_: org.json.JSONException) {
            throw ApiException.Decoding()
        } catch (error: Exception) {
            throw ApiException.transport(error)
        }
    }

    private class Round(val winner: String?, val retry: Boolean)

    private fun probeRound(urls: List<String>): Round {
        val winner = AtomicReference<String?>(null)
        val retry = AtomicBoolean(false)
        val pending = CountDownLatch(urls.size)
        val done = CountDownLatch(1)
        fun finish() {
            pending.countDown()
            if (winner.get() != null || pending.count == 0L) done.countDown()
        }
        val calls = urls.mapNotNull { url ->
            val request = try {
                healthRequest(url)
            } catch (_: Exception) {
                finish()
                return@mapNotNull null
            }
            val call = probeClient.newCall(request)
            call.enqueue(object : Callback {
                override fun onFailure(call: Call, e: IOException) {
                    if (!call.isCanceled() && !rejected(e)) retry.set(true)
                    finish()
                }

                override fun onResponse(call: Call, response: Response) {
                    try {
                        response.use {
                            if (healthy(it)) winner.compareAndSet(null, url)
                        }
                    } catch (_: Exception) {
                        if (!call.isCanceled()) retry.set(true)
                    } finally {
                        finish()
                    }
                }
            })
            call
        }
        val finished = try {
            done.await(3200, TimeUnit.MILLISECONDS)
        } catch (_: InterruptedException) {
            false
        }
        calls.forEach { it.cancel() }
        val found = winner.get()
        if (found != null) return Round(found, false)
        if (!finished) retry.set(true)
        return Round(null, retry.get())
    }

    private fun healthRequest(base: String): Request {
        return Request.Builder()
            .url(httpUrl(base, "v1/health"))
            .get()
            .header("Accept", "application/json")
            .build()
    }

    private fun healthy(response: Response): Boolean {
        if (response.code !in 200..299) return false
        val objectJson = JSONObject(response.body?.string().orEmpty())
        return objectJson.optBoolean("ok") && objectJson.optString("service") == "yunce"
    }

    private fun rejected(error: IOException): Boolean {
        val text = error.message.orEmpty()
        return text.contains("ECONNREFUSED", ignoreCase = true) ||
            text.contains("CLEARTEXT", ignoreCase = true) ||
            text.contains("Failed to connect", ignoreCase = true)
    }

    private fun data(request: Request, client: OkHttpClient): String {
        client.newCall(request).execute().use { response ->
            val payload = response.body?.string().orEmpty()
            if (response.code !in 200..299) {
                throw ApiException.Server(response.code, ApiException.explain(payload, response.code))
            }
            return payload
        }
    }

    private fun execute(request: Request, client: OkHttpClient) = try {
        val response = client.newCall(request).execute()
        if (response.code !in 200..299) {
            val payload = response.body?.string().orEmpty()
            response.close()
            throw ApiException.Server(response.code, ApiException.explain(payload, response.code))
        }
        response
    } catch (error: ApiException) {
        throw error
    } catch (error: Exception) {
        throw ApiException.transport(error)
    }

    private fun httpUrl(base: String, path: String, configure: okhttp3.HttpUrl.Builder.() -> Unit = {}): okhttp3.HttpUrl {
        val root = base.toHttpUrlOrNull() ?: throw ApiException.BadUrl()
        val clean = path.trimStart('/')
        return root.newBuilder().addPathSegments(clean).apply(configure).build()
    }

    private fun multipart(bundle: ExportBundle, progress: (Long, Long) -> Unit): RequestBody {
        val fields = linkedMapOf(
            "kind" to bundle.kind.wire,
            "width" to bundle.width.toString(),
            "height" to bundle.height.toString(),
        )
        if (bundle.duration != null) {
            fields["duration"] = String.format(java.util.Locale.US, "%.3f", bundle.duration)
        }
        if (bundle.takenAt != null) fields["taken_at"] = YunCeFormat.iso8601(bundle.takenAt)
        if (!bundle.contentId.isNullOrEmpty()) fields["content_id"] = bundle.contentId
        if (bundle.imageFilename != null) fields["image_filename"] = bundle.imageFilename
        if (bundle.videoFilename != null) fields["video_filename"] = bundle.videoFilename
        if (bundle.imageType != null) fields["image_type"] = bundle.imageType
        if (bundle.videoType != null) fields["video_type"] = bundle.videoType
        if (bundle.latitude != null && bundle.longitude != null) {
            fields["latitude"] = String.format(java.util.Locale.US, "%.8f", bundle.latitude)
            fields["longitude"] = String.format(java.util.Locale.US, "%.8f", bundle.longitude)
        }
        val files = mutableListOf<FilePart>()
        if (bundle.image != null && bundle.imageFilename != null) {
            files += FilePart("image", bundle.imageFilename, bundle.imageType ?: "application/octet-stream", bundle.image)
        }
        if (bundle.video != null && bundle.videoFilename != null) {
            files += FilePart("video", bundle.videoFilename, bundle.videoType ?: "application/octet-stream", bundle.video)
        }
        if (bundle.thumbnail != null) {
            files += FilePart("thumbnail", "thumbnail.jpg", "image/jpeg", bundle.thumbnail)
        }
        val boundary = "YunCe" + UUID.randomUUID().toString().replace("-", "")
        return StreamingMultipart(boundary, fields, files, progress)
    }
}

private data class FilePart(
    val field: String,
    val filename: String,
    val mime: String,
    val file: File,
)

private class StreamingMultipart(
    private val boundary: String,
    private val fields: Map<String, String>,
    private val files: List<FilePart>,
    private val progress: (Long, Long) -> Unit,
) : RequestBody() {
    private val chunks = mutableListOf<ByteArray>()
    private val fileOrder = mutableListOf<FilePart>()
    private val length: Long

    init {
        var total = 0L
        for ((key, value) in fields) {
            val clean = value.replace("\r", "").replace("\n", "")
            val bytes = "--$boundary\r\nContent-Disposition: form-data; name=\"$key\"\r\n\r\n$clean\r\n"
                .toByteArray(Charsets.UTF_8)
            chunks += bytes
            total += bytes.size
            fileOrder += PLACEHOLDER
        }
        val realFiles = mutableListOf<FilePart>()
        for (file in files) {
            val header = buildString {
                append("--").append(boundary).append("\r\n")
                append(contentDisposition(file.field, file.filename))
                append("Content-Type: ").append(file.mime).append("\r\n")
                append("Content-Transfer-Encoding: binary\r\n\r\n")
            }.toByteArray(Charsets.UTF_8)
            chunks += header
            total += header.size
            total += file.file.length()
            val crlf = "\r\n".toByteArray(Charsets.UTF_8)
            chunks += crlf
            total += crlf.size
            realFiles += file
        }
        val end = "--$boundary--\r\n".toByteArray(Charsets.UTF_8)
        chunks += end
        total += end.size
        fileOrder.clear()
        fileOrder += realFiles
        length = total
    }

    override fun contentType() = "multipart/form-data; boundary=$boundary".toMediaType()

    override fun contentLength() = length

    override fun writeTo(sink: BufferedSink) {
        var sent = 0L
        var fileIndex = 0
        var chunkIndex = 0
        val fieldCount = fields.size
        repeat(fieldCount) {
            val bytes = chunks[chunkIndex++]
            sink.write(bytes)
            sent += bytes.size
        }
        for (file in fileOrder) {
            val header = chunks[chunkIndex++]
            sink.write(header)
            sent += header.size
            file.file.source().use { source ->
                val buffer = okio.Buffer()
                while (true) {
                    val read = source.read(buffer, 256 * 1024)
                    if (read == -1L) break
                    sink.write(buffer, read)
                    sent += read
                    sink.flush()
                    progress(sent, length)
                }
            }
            val crlf = chunks[chunkIndex++]
            sink.write(crlf)
            sent += crlf.size
            fileIndex += 1
        }
        val end = chunks[chunkIndex]
        sink.write(end)
        sent += end.size
        progress(sent, length)
    }

    companion object {
        private val PLACEHOLDER = FilePart("", "", "", File(""))
    }
}

private fun contentDisposition(field: String, filename: String): String {
    val ascii = buildString {
        for (scalar in filename) {
            val value = scalar.code
            append(if (value in 0x20..0x7e && scalar != '"' && scalar != '\\') scalar else '_')
        }
    }
    val encoded = android.net.Uri.encode(filename, "/")
    return "Content-Disposition: form-data; name=\"$field\"; filename=\"$ascii\"; filename*=UTF-8''$encoded\r\n"
}
