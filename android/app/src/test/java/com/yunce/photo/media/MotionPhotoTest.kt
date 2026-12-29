package com.yunce.photo.media

import com.yunce.photo.model.ArchiveException
import java.io.File
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class MotionPhotoTest {
    @get:Rule val folder = TemporaryFolder()

    // 只测试封装边界。静图的扫描区包含转义的 FF，视频用不同的 ftyp 标识容器。
    private val stillBytes = byteArrayOf(-1, -40, -1, -38, 0, 2, 5, -1, 0, 6, -1, -39)
    private fun clip(brand: String) =
        byteArrayOf(0, 0, 0, 24) + "ftyp$brand".toByteArray() + ByteArray(48) { it.toByte() }

    private fun file(name: String, bytes: ByteArray) = folder.newFile(name).apply { writeBytes(bytes) }

    private fun checkMotion(file: File, video: ByteArray, timestamp: Long) {
        val bytes = file.readBytes()
        val videoStart = bytes.size - video.size
        assertTrue(MotionPhoto.isJpeg(file))
        assertEquals(MotionSpan(videoStart.toLong(), timestamp, file.length()), MotionPhoto.spanOf(file))
        assertArrayEquals(stillBytes.drop(2).toByteArray(), bytes.copyOfRange(videoStart - stillBytes.size + 2, videoStart))
        assertArrayEquals(video, bytes.copyOfRange(videoStart, bytes.size))
        val text = bytes.toString(Charsets.ISO_8859_1)
        assertTrue(text.contains("Item:Mime=\"video/mp4\""))
        assertEquals(1, Regex("Item:Semantic=\"MotionPhoto\"").findAll(text).count())
    }

    @Test
    fun movUsesConvertedMp4AndLeavesBothOriginalsUntouched() = runBlocking {
        val jpeg = file("still.jpg", stillBytes)
        val movie = file("original.mov", clip("qt  "))
        val target = clip("mp42")
        val motion = MotionPhoto.assemble(jpeg, movie, folder.newFolder(), -1L) { input, output ->
            assertEquals(movie, input)
            output.writeBytes(target)
        }
        checkMotion(motion, target, -1L)
        assertArrayEquals(stillBytes, jpeg.readBytes())
        assertArrayEquals(clip("qt  "), movie.readBytes())
    }

    @Test
    fun mp4IsCopiedVerbatimAndExistingMotionMetadataIsReplaced() = runBlocking {
        val jpeg = file("still.jpg", stillBytes)
        val mp4 = file("video.mp4", clip("isom"))
        val first = MotionPhoto.assemble(jpeg, mp4, folder.newFolder(), 0L) { _, _ -> error("不应转换 MP4") }
        checkMotion(first, clip("isom"), 0L)
        val second = MotionPhoto.assemble(first, mp4, folder.newFolder(), 900_000L) { _, _ -> error("不应转换 MP4") }
        checkMotion(second, clip("isom"), 900_000L)
    }

    @Test
    fun conversionFailureOrInvalidOutputCannotPublishTheOriginalPair() = runBlocking {
        val jpeg = file("still.jpg", stillBytes)
        val movie = file("original.mov", clip("qt  "))
        val work = folder.newFolder()
        val cancelled = runCatching {
            MotionPhoto.assemble(jpeg, movie, work, 0L) { _, _ -> throw CancellationException() }
        }
        assertTrue(cancelled.exceptionOrNull() is CancellationException)
        val invalid = runCatching {
            MotionPhoto.assemble(jpeg, movie, work, 0L) { source, output -> source.copyTo(output) }
        }
        assertTrue(invalid.exceptionOrNull() is ArchiveException)
        assertFalse(File(work, "motion.jpg").exists())
    }

    @Test
    fun motionPhotoNameEndsInMpWithoutDuplicatingTheMarker() {
        assertEquals("IMG_1001_MP.jpg", MotionPhoto.displayName("IMG_1001.HEIC"))
        assertEquals("IMG_1001_MP.jpg", MotionPhoto.displayName("IMG_1001_MP.jpg"))
        assertEquals("PXL_001.MP.jpg", MotionPhoto.displayName("PXL_001.MP.jpg"))
    }
}
