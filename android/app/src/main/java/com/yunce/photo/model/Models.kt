package com.yunce.photo.model

import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import org.json.JSONObject
import java.io.FileNotFoundException
import java.io.IOException
import java.net.ProtocolException
import java.net.UnknownServiceException
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import javax.net.ssl.SSLHandshakeException
import javax.net.ssl.SSLPeerUnverifiedException
import kotlin.math.abs
import kotlin.math.roundToInt

enum class PhotoKind(val wire: String, val title: String) {
    Image("image", "照片"),
    Live("live", "实况图"),
    Video("video", "视频");

    companion object {
        fun from(wire: String): PhotoKind = entries.firstOrNull { it.wire == wire } ?: Image
    }
}

enum class LibraryFilter(val title: String, val kindQuery: String?) {
    All("全部", null),
    Live("实况", "live"),
    Image("照片", "image"),
    Video("视频", "video"),
}

enum class MediaRole(val path: String) {
    Thumbnail("thumbnail"),
    Image("image"),
    Video("video");

    fun filename(photo: CloudPhoto): String = when (this) {
        Thumbnail -> "thumb.jpg"
        Image -> "image." + fileExt(photo.imageFilename, "jpg")
        Video -> "video." + fileExt(photo.videoFilename, "mov")
    }
}

fun fileExt(filename: String?, fallback: String): String {
    val value = filename?.substringAfterLast('.', "")?.lowercase(Locale.US) ?: return fallback
    if (!extPattern.matches(value)) return fallback
    return value
}

private val extPattern = Regex("^[a-z0-9]{1,8}$")

data class UploadDevice(val id: String, val name: String) {
    companion object {
        const val UNKNOWN = "unknown"

        fun android(id: String, brand: String, model: String, systemName: String? = null): UploadDevice {
            val manufacturer = brand.trim().takeUnless { it.equals("unknown", true) }.orEmpty()
            val product = model.trim().takeUnless { it.equals("unknown", true) }.orEmpty()
            // 系统设备名可能包含机主姓名。只采用与本机品牌吻合的机型格式。
            val displayModel = systemName?.trim()?.takeIf {
                manufacturer.isNotBlank() && it.startsWith("$manufacturer ", ignoreCase = true) &&
                    marketingName.matches(it)
            }
            val label = when {
                displayModel != null -> displayModel
                product.startsWith(manufacturer, ignoreCase = true) -> product
                else -> "$manufacturer $product".trim()
            }
            return UploadDevice(id, label.ifBlank { "Android" }.take(48))
        }

        private val marketingName = Regex(
            """(?:HUAWEI|vivo|HONOR|iQOO|OPPO|Xiaomi|Redmi|OnePlus|Samsung) (?:Mate|nova|Pura|Galaxy|Magic|Find|Note|Reno)? *[A-Z]{0,3}\d{1,4}[A-Z]?(?: *(?:Pro|Plus|Ultra|Max|SE|Lite|Mini|5G|\+)){0,3}""",
            RegexOption.IGNORE_CASE,
        )
    }
}

internal fun List<UploadDevice>.includesDevice(selected: UploadDevice?): Boolean = when (selected?.id) {
    null -> true
    UploadDevice.UNKNOWN -> isEmpty()
    else -> any { it.id == selected.id }
}

internal fun List<UploadDevice>.withDevices(added: List<UploadDevice>): List<UploadDevice> {
    if (added.all { it in this }) return this
    return (this + added).associateBy { it.id }.values.sortedWith(
        compareBy<UploadDevice> { it.id == UploadDevice.UNKNOWN }.thenBy { it.name }.thenBy { it.id }
    )
}

data class CloudPhoto(
    val id: String,
    val kind: PhotoKind,
    val width: Int,
    val height: Int,
    val duration: Double?,
    val takenAt: Long?,
    val createdAt: Long,
    val byteSize: Long,
    val imageFilename: String?,
    val videoFilename: String?,
    val imageType: String?,
    val videoType: String?,
    val hasImage: Boolean,
    val hasVideo: Boolean,
    val hasThumbnail: Boolean?,
    val contentId: String?,
    val deduped: Boolean,
    val latitude: Double?,
    val longitude: Double?,
    val devices: List<UploadDevice> = emptyList(),
) {
    val displayDate: Long get() = takenAt ?: createdAt
}

data class PhotoPage(
    val items: List<CloudPhoto>,
    val total: Int,
    val liveCount: Int,
    val nextBefore: String?,
    val devices: List<UploadDevice>? = null,
)

data class PhotoSection(
    val day: Long,
    val photos: List<CloudPhoto>,
) {
    val title: String get() = YunCeFormat.dayTitle(day)
}

data class UploadPace(
    val progress: Double = 0.0,
    val bytesSent: Long = 0,
    val bytesExpected: Long = 0,
    val speedText: String = "",
    val speedBytes: Double = 0.0,
)

data class UploadJob(
    val id: String,
    val localIdentifier: String,
    val title: String,
    val phase: String,
    val progress: Double,
    val error: String? = null,
    val speedText: String = "",
    val speedBytes: Double = 0.0,
    val bytesSent: Long = 0,
    val bytesExpected: Long = 0,
    val uploadSession: String? = null,
    val exportDirectory: String? = null,
)

data class UploadLogLine(
    val id: String,
    val time: Long,
    val message: String,
)

data class ExportBundle(
    val directory: java.io.File,
    val kind: PhotoKind,
    val image: java.io.File?,
    val video: java.io.File?,
    val thumbnail: java.io.File?,
    val imageFilename: String?,
    val videoFilename: String?,
    val imageType: String?,
    val videoType: String?,
    val width: Int,
    val height: Int,
    val duration: Double?,
    val takenAt: Long?,
    val contentId: String?,
    val latitude: Double?,
    val longitude: Double?,
)

object ServerUrl {
    fun normalize(raw: String): String? {
        var text = raw.trim()
        if (text.isEmpty()) return null
        if (!text.contains("://")) text = "http://$text"
        val url = text.toHttpUrlOrNull() ?: return null
        val scheme = url.scheme.lowercase(Locale.US)
        if (scheme != "http" && scheme != "https") return null
        if (url.host.isEmpty()) return null
        return url.toString().trimEnd('/')
    }

    fun canonical(raw: String): String? = normalize(raw)

    fun candidates(raw: String): List<String> {
        val text = raw.trim()
        if (text.isEmpty()) return emptyList()
        val found = mutableListOf<String>()
        val json = runCatching { JSONObject(text) }.getOrNull()
        val urls = json?.optJSONArray("urls")
        if (json != null && urls != null) {
            for (index in 0 until urls.length()) {
                val item = urls.optString(index)
                if (item.isNotEmpty()) found += item
            }
        } else {
            found += text.split(Regex("[\\s,，]+")).filter { it.isNotBlank() }
        }
        val seen = LinkedHashSet<String>()
        for (item in found) {
            val canonical = canonical(item) ?: continue
            seen += canonical
        }
        return seen.toList()
    }
}

object YunCeFormat {
    fun dayTitle(date: Long, now: Long = System.currentTimeMillis()): String {
        if (startOfDay(date) == startOfDay(now)) return "今天"
        val yesterday = Calendar.getInstance().apply { timeInMillis = now; add(Calendar.DATE, -1) }.timeInMillis
        if (startOfDay(date) == startOfDay(yesterday)) return "昨天"
        val pattern = if (yearOf(date) == yearOf(now)) "M月d日 EEEE" else "y年M月d日"
        return SimpleDateFormat(pattern, Locale.CHINA).format(Date(date))
    }

    fun fullDate(date: Long, weekday: Boolean = false): String {
        val pattern = if (weekday) "yyyy年M月d日 EEEE HH:mm" else "yyyy年M月d日 HH:mm"
        return SimpleDateFormat(pattern, Locale.CHINA).format(Date(date))
    }

    fun viewerDate(date: Long, now: Long = System.currentTimeMillis()): Pair<String, String> {
        val title = when {
            startOfDay(date) == startOfDay(now) -> "今天"
            startOfDay(date) == startOfDay(yesterdayOf(now)) -> "昨天"
            yearOf(date) == yearOf(now) -> SimpleDateFormat("M月d日", Locale.CHINA).format(Date(date))
            else -> SimpleDateFormat("y年M月d日", Locale.CHINA).format(Date(date))
        }
        val time = SimpleDateFormat("a h:mm", Locale.CHINA).format(Date(date))
        return title to time
    }

    fun duration(seconds: Double): String {
        if (seconds < 60) return String.format(Locale.CHINA, "%.1f 秒", seconds)
        val whole = seconds.roundToInt()
        return String.format(Locale.US, "%d:%02d", whole / 60, whole % 60)
    }

    fun clock(date: Long): String {
        val formatter = SimpleDateFormat("HH:mm:ss", Locale.US)
        return formatter.format(Date(date))
    }

    fun videoClock(seconds: Double): String {
        if (!seconds.isFinite() || seconds <= 0) return "0:00"
        val total = seconds.toInt()
        val hours = total / 3600
        val minutes = (total % 3600) / 60
        val secs = total % 60
        return if (hours > 0) {
            String.format(Locale.US, "%d:%02d:%02d", hours, minutes, secs)
        } else {
            String.format(Locale.US, "%d:%02d", minutes, secs)
        }
    }

    fun speed(bytesPerSecond: Double): String {
        if (!bytesPerSecond.isFinite() || bytesPerSecond <= 1) return "0 KB/秒"
        return fileSize(bytesPerSecond.roundToInt().toLong()) + "/秒"
    }

    fun iso8601(date: Long): String {
        val formatter = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.US)
        formatter.timeZone = TimeZone.getTimeZone("UTC")
        return formatter.format(Date(date))
    }

    fun fileSize(bytes: Long): String {
        val units = arrayOf("B", "KB", "MB", "GB", "TB")
        var value = abs(bytes).toDouble()
        var index = 0
        while (value >= 1000 && index < units.lastIndex) {
            value /= 1000.0
            index += 1
        }
        if (index == 0) return "${abs(bytes)} B"
        val number = if (value >= 10) {
            String.format(Locale.US, "%.0f", value)
        } else {
            String.format(Locale.US, "%.1f", value)
        }
        return "$number ${units[index]}"
    }

    fun coordinateText(latitude: Double, longitude: Double): String {
        val lat = if (latitude >= 0) {
            String.format(Locale.US, "北纬 %.5f", latitude)
        } else {
            String.format(Locale.US, "南纬 %.5f", -latitude)
        }
        val lon = if (longitude >= 0) {
            String.format(Locale.US, "东经 %.5f", longitude)
        } else {
            String.format(Locale.US, "西经 %.5f", -longitude)
        }
        return "$lat，$lon"
    }
}

private fun yesterdayOf(now: Long): Long {
    return Calendar.getInstance().apply {
        timeInMillis = now
        add(Calendar.DATE, -1)
    }.timeInMillis
}

fun startOfDay(time: Long): Long {
    val calendar = Calendar.getInstance()
    calendar.timeInMillis = time
    calendar.set(Calendar.HOUR_OF_DAY, 0)
    calendar.set(Calendar.MINUTE, 0)
    calendar.set(Calendar.SECOND, 0)
    calendar.set(Calendar.MILLISECOND, 0)
    return calendar.timeInMillis
}

private fun yearOf(time: Long): Int {
    val calendar = Calendar.getInstance()
    calendar.timeInMillis = time
    return calendar.get(Calendar.YEAR)
}

fun List<CloudPhoto>.groupedByDay(): List<PhotoSection> {
    val sections = mutableListOf<PhotoSection>()
    var day = Long.MIN_VALUE
    var bucket = mutableListOf<CloudPhoto>()
    for (photo in this) {
        val photoDay = startOfDay(photo.displayDate)
        if (bucket.isNotEmpty() && photoDay == day) {
            bucket.add(photo)
        } else {
            if (bucket.isNotEmpty()) sections.add(PhotoSection(day, bucket))
            day = photoDay
            bucket = mutableListOf(photo)
        }
    }
    if (bucket.isNotEmpty()) sections.add(PhotoSection(day, bucket))
    return sections
}

internal fun JSONObject.uploadDevices(): List<UploadDevice>? {
    val devices = optJSONArray("devices") ?: return null
    return buildList {
        for (index in 0 until devices.length()) {
            val entry = devices.optJSONObject(index) ?: continue
            val id = entry.optionalString("id") ?: continue
            val name = entry.optionalString("name") ?: continue
            add(UploadDevice(id, name))
        }
    }
}

fun parseCloudPhoto(objectJson: JSONObject): CloudPhoto {
    return CloudPhoto(
        id = objectJson.getString("id"),
        kind = PhotoKind.from(objectJson.optString("kind")),
        width = objectJson.optInt("width"),
        height = objectJson.optInt("height"),
        duration = objectJson.optionalDouble("duration"),
        takenAt = objectJson.optionalString("taken_at")?.let { parseIsoOrNull(it) },
        createdAt = parseIso(objectJson.getString("created_at")),
        byteSize = objectJson.optLong("byte_size"),
        imageFilename = objectJson.optionalString("image_filename"),
        videoFilename = objectJson.optionalString("video_filename"),
        imageType = objectJson.optionalString("image_type"),
        videoType = objectJson.optionalString("video_type"),
        hasImage = objectJson.optBoolean("has_image"),
        hasVideo = objectJson.optBoolean("has_video"),
        hasThumbnail = if (objectJson.has("has_thumbnail")) objectJson.optBoolean("has_thumbnail") else null,
        contentId = objectJson.optionalString("content_id"),
        deduped = objectJson.optBoolean("deduped", false),
        latitude = objectJson.optionalDouble("latitude"),
        longitude = objectJson.optionalDouble("longitude"),
        devices = objectJson.uploadDevices().orEmpty(),
    )
}

fun parsePhotoPage(objectJson: JSONObject): PhotoPage {
    val itemsJson = objectJson.optJSONArray("items")
    val items = buildList {
        if (itemsJson != null) {
            for (index in 0 until itemsJson.length()) {
                val item = itemsJson.optJSONObject(index) ?: continue
                add(parseCloudPhoto(item))
            }
        }
    }
    return PhotoPage(
        items = items,
        total = objectJson.optInt("total"),
        liveCount = objectJson.optInt("live_count"),
        nextBefore = objectJson.optionalString("next_before"),
        devices = objectJson.uploadDevices(),
    )
}

fun parseIso(value: String): Long {
    return parseIsoOrNull(value) ?: throw ApiException.Decoding()
}

fun parseIsoOrNull(value: String): Long? {
    val patterns = arrayOf(
        "yyyy-MM-dd'T'HH:mm:ss'Z'",
        "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'",
        "yyyy-MM-dd'T'HH:mm:ssX",
        "yyyy-MM-dd'T'HH:mm:ss.SSSX",
    )
    for (pattern in patterns) {
        try {
            val formatter = SimpleDateFormat(pattern, Locale.US)
            formatter.timeZone = TimeZone.getTimeZone("UTC")
            return formatter.parse(value)?.time
        } catch (_: Exception) {
        }
    }
    return null
}

private fun JSONObject.optionalString(key: String): String? {
    if (!has(key) || isNull(key)) return null
    val value = optString(key)
    return value.ifEmpty { null }
}

private fun JSONObject.optionalDouble(key: String): Double? {
    if (!has(key) || isNull(key)) return null
    val value = optDouble(key)
    return if (value.isNaN()) null else value
}

sealed class ApiException(message: String) : Exception(message) {
    class BadUrl : ApiException("服务器地址不正确。例如 http://192.168.1.8:8787")
    class Server(val status: Int, message: String) : ApiException(message) {
        val savingUpload = status == 503 && message.contains("正在保存")
    }
    class Transport(message: String, val retryable: Boolean) : ApiException(message)
    class Decoding : ApiException("服务器返回的数据无法识别")
    class UploadSessionMismatch : ApiException("文件与已有会话不一致")

    companion object {
        fun explain(body: String, status: Int): String {
            val detail = runCatching { JSONObject(body).optString("detail") }.getOrNull()
            if (!detail.isNullOrEmpty()) return detail
            if (status == 413) return "文件太大"
            return "服务器错误（$status）"
        }

        fun transport(error: Throwable): Transport {
            val text = error.message.orEmpty()
            val message = when {
                text.contains("CLEARTEXT", ignoreCase = true) ->
                    "这个地址被系统拦截了。同一 Wi-Fi 下的局域网 IP 可以用 http，公网地址需要 https。"
                text.contains("timeout", ignoreCase = true) ||
                    text.contains("Failed to connect", ignoreCase = true) ||
                    text.contains("Unable to resolve", ignoreCase = true) ||
                    text.contains("Network is unreachable", ignoreCase = true) ->
                    "连不上服务器。请确认电脑已启动云册，手机和电脑在同一个 Wi-Fi，地址填电脑的局域网 IP，不要填 localhost。"
                else -> text.ifEmpty { "连不上服务器。请确认电脑已启动云册，手机和电脑在同一个 Wi-Fi。" }
            }
            val retryable = error is IOException && error !is FileNotFoundException &&
                error !is UnknownServiceException && error !is ProtocolException &&
                error !is SSLHandshakeException && error !is SSLPeerUnverifiedException
            return Transport(message, retryable)
        }
    }
}

class ArchiveException(message: String) : Exception(message)
