package com.yunce.photo.media

import com.yunce.photo.model.YunCeFormat
import java.time.Instant
import java.time.ZoneOffset
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class MediaTimeTest {
    private val zone = ZoneOffset.ofHours(8)
    private val timestamp = Instant.parse("2024-02-28T16:03:04Z").toEpochMilli()
    private val screenshot = "Screenshot_20240229_000304.png"

    @Test
    fun captureMetadataWinsOverFilenameAndFileTimes() {
        val dates = MediaDates(takenMillis = timestamp + 321, modifiedSeconds = 1_730_000_000)
        assertEquals(timestamp + 321, dates.resolve(screenshot, zone) { error("不需要再读取 EXIF") })
        assertEquals(timestamp + 1000, dates.copy(takenMillis = 0).resolve(screenshot, zone) { timestamp + 1000 })
    }

    @Test
    fun screenshotUsesDeviceLocalTimeAndUploadsTheCorrectUtcInstant() {
        val dates = MediaDates(modifiedSeconds = 1_730_000_000, addedSeconds = 1_740_000_000)
        for (name in listOf(
            screenshot, "Screenshot_2024_0229_000304.jpg", "Screenshot_20240229-000304_Settings.png",
            "Screenshot_2024-02-29-00-03-04-125_com.example.png", "截屏_2024.02.29 00.03.04.png",
            "IMG_20240229_000304123.JPG", "VID_20240229000304.mp4",
        )) {
            val resolved = dates.resolve(name, zone) { null }
            assertEquals(name, timestamp, resolved)
            assertEquals("2024-02-28T16:03:04Z", YunCeFormat.iso8601(requireNotNull(resolved)))
        }
    }

    @Test
    fun invalidNamesAndUnrelatedIdsFallBackToOriginalModificationTime() {
        val dates = MediaDates(takenMillis = -1, modifiedSeconds = 1_680_000_000, addedSeconds = 1_690_000_000)
        for (name in listOf(
            null, "Screenshot_20230229_123456.png", "Screenshot_20240301_250000.png",
            "Screenshot_20240101.png", "photo_1202402290003045.jpg", "image.jpg",
        )) {
            assertEquals(name, 1_680_000_000_000L, dates.resolve(name, zone) { null })
        }
    }

    @Test
    fun usesAddedTimeInSecondsWhenModifiedIsMissingOrInvalid() {
        for (invalid in listOf(null, 0L, -1L, Long.MAX_VALUE)) {
            val dates = MediaDates(invalid, invalid, 1_690_000_000L)
            assertEquals(1_690_000_000_000L, dates.resolve(null, zone) { null })
        }
        assertNull(MediaDates().resolve("image.png", zone) { null })
        assertNull(MediaDates(0, 0, 0).resolve(null, zone) { null })
    }

    @Test
    fun exifUsesRecordedOffsetOrFallsBackToLocalZone() {
        val exif = "2024:02:29 00:03:04"
        assertEquals(timestamp, MediaTime.fromExif(exif, "+08:00", ZoneOffset.UTC))
        assertEquals(timestamp, MediaTime.fromExif(exif, null, zone))
        assertEquals(timestamp, MediaTime.fromExif(exif, "  :  ", zone))
        assertNull(MediaTime.fromExif("2023:02:29 00:03:04", null, zone))
        assertNull(MediaTime.fromExif("0000:00:00 00:00:00", null, zone))
    }

    @Test
    fun videoDatesRespectUtcAndOffsetsAndIgnorePlaceholderDates() {
        assertEquals(timestamp, MediaTime.fromVideo("20240228T160304.000Z"))
        assertEquals(timestamp, MediaTime.fromVideo("2024-02-29T00:03:04+08:00"))
        assertEquals(timestamp, MediaTime.fromVideo("20240229T000304+0800"))
        for (invalid in listOf(null, "bad", "19040101T000000.000Z", "19700101T000000Z", "20240229T000304+2500")) {
            assertNull(MediaTime.fromVideo(invalid))
        }
    }
}
