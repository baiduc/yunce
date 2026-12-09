package com.yunce.photo.net

import com.yunce.photo.model.ApiException
import com.yunce.photo.model.CloudPhoto
import com.yunce.photo.model.ExportBundle
import com.yunce.photo.model.PhotoPage
import com.yunce.photo.model.YunCeFormat
import com.yunce.photo.model.parseCloudPhoto
import com.yunce.photo.model.parsePhotoPage
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody
import okhttp3.RequestBody.Companion.toRequestBody
import okio.BufferedSink
import okio.source
import org.json.JSONObject
import java.io.File
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.TimeUnit
import kotlin.coroutines.cancellation.CancellationException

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
    fun hex(kind: String, image: File?, video: File?): String {
        val digest = MessageDigest.getInstance("SHA-256")
        digest.update(kind.toByteArray(Charsets.UTF_8))
        digest.update(0.toByte())
        if (image != null) consume(image, digest)
        digest.update(0.toByte())
        if (video != null) consume(video, digest)
        return digest.digest().joinToString("") { "%02x".format(it) }
    }

    private fun consume(file: File, digest: MessageDigest) {
        file.inputStream().use { input ->
            val buffer = ByteArray(1024 * 1024)
            while (true) {
                val read = input.read(buffer)
                if (read < 0) break
                digest.update(buffer, 0, read)
            }
        }
    }
}

class ApiClient {
    private val jsonClient = OkHttpClient.Builder()
        .connectTimeout(30, TimeUnit.SECONDS)
        .readTimeout(60, TimeUnit.SECONDS)
        .writeTimeout(60, TimeUnit.SECONDS)
        .callTimeout(60, TimeUnit.SECONDS)
        .build()

    private val probeClient = OkHttpClient.Builder()
        .connectTimeout(2500, TimeUnit.MILLISECONDS)
        .readTimeout(2500, TimeUnit.MILLISECONDS)
        .writeTimeout(2500, TimeUnit.MILLISECONDS)
        .callTimeout(3, TimeUnit.SECONDS)
        .retryOnConnectionFailure(false)
        .build()

    private val transferClient = OkHttpClient.Builder()
        .connectTimeout(30, TimeUnit.SECONDS)
        .readTimeout(5, TimeUnit.MINUTES)
        .writeTimeout(5, TimeUnit.MINUTES)
        .callTimeout(60, TimeUnit.MINUTES)
        .retryOnConnectionFailure(false)
        .build()

    fun probe(base: String): Boolean {
        val first = probeOnce(base)
        if (first == ProbeResult.Ok || first == ProbeResult.Rejected) return first == ProbeResult.Ok
        try {
            Thread.sleep(350)
        } catch (_: InterruptedException) {
            return false
        }
        return probeOnce(base) == ProbeResult.Ok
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

    fun storedCopy(bundle: ExportBundle, base: String): CloudPhoto? = attempt {
        val digest = ContentDigest.hex(bundle.kind.wire, bundle.image, bundle.video)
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
        jsonClient.newCall(request).execute().use { response ->
            val payload = response.body?.string().orEmpty()
            if (response.code == 404) return@use null
            if (response.code !in 200..299) {
                throw ApiException.Server(response.code, ApiException.explain(payload, response.code))
            }
            parseCloudPhoto(JSONObject(payload))
        }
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

    fun download(url: String, destination: File, progress: (Double) -> Unit): File = attempt {
        if (destination.isFile && destination.length() > 0) {
            progress(1.0)
            return destination
        }
        destination.parentFile?.mkdirs()
        val request = Request.Builder().url(url).get().header("Accept", "application/json").build()
        transferClient.newCall(request).execute().use { response ->
            val payload = response.body ?: throw ApiException.Decoding()
            if (response.code !in 200..299) {
                val text = payload.string()
                throw ApiException.Server(response.code, ApiException.explain(text, response.code))
            }
            val total = payload.contentLength()
            val partial = File(destination.parentFile, destination.name + ".part")
            partial.outputStream().use { output ->
                val source = payload.byteStream()
                val buffer = ByteArray(256 * 1024)
                var sent = 0L
                while (true) {
                    val read = source.read(buffer)
                    if (read < 0) break
                    output.write(buffer, 0, read)
                    sent += read
                    if (total > 0) progress((sent.toDouble() / total).coerceIn(0.0, 1.0))
                }
            }
            if (destination.exists()) destination.delete()
            if (!partial.renameTo(destination)) {
                partial.copyTo(destination, overwrite = true)
                partial.delete()
            }
            progress(1.0)
            return destination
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

    private enum class ProbeResult { Ok, Rejected, Transient }

    private fun probeOnce(base: String): ProbeResult {
        val request = Request.Builder()
            .url(httpUrl(base, "v1/health"))
            .get()
            .header("Accept", "application/json")
            .build()
        return try {
            probeClient.newCall(request).execute().use { response ->
                if (response.code !in 200..299) return ProbeResult.Rejected
                val objectJson = JSONObject(response.body?.string().orEmpty())
                val matched = objectJson.optBoolean("ok") && objectJson.optString("service") == "yunce"
                if (matched) ProbeResult.Ok else ProbeResult.Rejected
            }
        } catch (error: Exception) {
            if (error is CancellationException) return ProbeResult.Rejected
            val text = error.message.orEmpty()
            if (text.contains("ECONNREFUSED", ignoreCase = true) ||
                text.contains("CLEARTEXT", ignoreCase = true) ||
                text.contains("Failed to connect", ignoreCase = true)
            ) {
                ProbeResult.Rejected
            } else {
                ProbeResult.Transient
            }
        }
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

    private fun String.toHttpUrlOrNull() = okhttp3.HttpUrl.Companion.toHttpUrlOrNull(this)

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
