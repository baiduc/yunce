package com.yunce.photo.media

import java.time.DateTimeException
import java.time.LocalDateTime
import java.time.ZoneId
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter
import java.time.format.ResolverStyle
import java.util.Locale

// 服务端的时间用四位年份表示，拒绝超范围数据，防止溢出或把毫秒再次乘以 1000。
private const val LAST_SECOND = 253_402_300_799L

/** MediaStore 的拍摄时间用毫秒，原文件修改时间、入库时间用秒。 */
internal data class MediaDates(
    val takenMillis: Long? = null,
    val modifiedSeconds: Long? = null,
    val addedSeconds: Long? = null,
) {
    fun resolve(name: String?, zone: ZoneId = ZoneId.systemDefault(), embedded: () -> Long?): Long? =
        takenMillis?.takeIf { it in 1..(LAST_SECOND * 1000 + 999) }
            ?: embedded()
            ?: MediaTime.fromName(name, zone)
            ?: secondsToMillis(modifiedSeconds)
            ?: secondsToMillis(addedSeconds)

    private fun secondsToMillis(seconds: Long?): Long? =
        seconds?.takeIf { it in 1..LAST_SECOND }?.times(1000L)
}

internal object MediaTime {
    private val exifFormat = DateTimeFormatter.ofPattern("uuuu:MM:dd HH:mm:ss", Locale.ROOT)
        .withResolverStyle(ResolverStyle.STRICT)

    fun fromExif(value: String?, offset: String?, zone: ZoneId = ZoneId.systemDefault()): Long? {
        if (value.isNullOrBlank()) return null
        val local = try {
            LocalDateTime.parse(value.trim(), exifFormat)
        } catch (_: DateTimeException) {
            return null
        }
        val sourceZone = try {
            offset?.trim()?.let { ZoneOffset.of(it) } ?: zone
        } catch (_: DateTimeException) {
            zone
        }
        return local.atZone(sourceZone).toInstant().toEpochMilli()
    }

    // 只认完整年月日和时分秒，兼容 Screenshot_20240102_030405、2024_0102_030405 和带分隔符的截图名。
    private val filename = Regex(
        """(?<!\d)((?:19|20)\d{2})[-_.]?(\d{2})[-_.]?(\d{2})[ T_.-]?(\d{2})[._:-]?(\d{2})[._:-]?(\d{2})(?:\d{3})?(?!\d)""",
    )
    private val videoDate = Regex(
        """(\d{4})-?(\d{2})-?(\d{2})[T ](\d{2}):?(\d{2}):?(\d{2})(?:\.\d+)?(Z|[+-]\d{2}:?\d{2})""",
    )

    fun fromName(name: String?, zone: ZoneId): Long? {
        if (name == null) return null
        val match = filename.find(name.substringBeforeLast('.')) ?: return null
        return parse(match, zone)
    }

    fun fromVideo(value: String?): Long? {
        val match = videoDate.matchEntire(value?.trim() ?: return null) ?: return null
        val offset = try {
            ZoneOffset.of(match.groupValues[7])
        } catch (_: DateTimeException) {
            return null
        }
        // 部分容器用 1904 年或 Unix 纪元起点表示没有创建时间。
        return parse(match, offset)?.takeIf { it > 0 }
    }

    private fun parse(match: MatchResult, zone: ZoneId): Long? {
        val (year, month, day, hour, minute, second) = match.destructured
        return try {
            LocalDateTime.of(year.toInt(), month.toInt(), day.toInt(), hour.toInt(), minute.toInt(), second.toInt())
                .atZone(zone).toInstant().toEpochMilli()
        } catch (_: DateTimeException) {
            null
        }
    }
}
