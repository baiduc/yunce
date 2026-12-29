package com.yunce.photo.media

import com.yunce.photo.model.ArchiveException
import com.yunce.photo.model.ExportBundle
import com.yunce.photo.model.PhotoKind
import java.nio.ByteBuffer
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class HuaweiMotionPhotoTest {
    @get:Rule val folder = TemporaryFolder()

    private val jpeg = byteArrayOf(-1, -40, -1, -38, 0, 2, 5, -1, 0, 6, -1, -39)
    private val ftyp = box("ftyp", "mp42".toByteArray() + ByteArray(4) + "isom".toByteArray())
    private val mdat = box("mdat", ByteArray(64) { it.toByte() })
    private val movie = ftyp + box("free", ByteArray(4)) + mdat + track("vide")

    private fun box(type: String, data: ByteArray): ByteArray = ByteBuffer.allocate(8 + data.size)
        .putInt(8 + data.size).put(type.toByteArray()).put(data).array()

    private fun track(handler: String): ByteArray {
        val hdlr = box("hdlr", ByteArray(8) + handler.toByteArray())
        return box("moov", box("trak", box("mdia", hdlr)))
    }

    private fun footer(length: Int): ByteArray =
        ("v6_f0".padEnd(20) + "0:12".padEnd(20) + "LIVE_${length + 20}".padEnd(20)).toByteArray()

    private fun checkSplit(still: ByteArray, video: ByteArray, trailer: ByteArray) = runBlocking {
        val original = still + video + trailer
        val file = folder.newFile().apply { writeBytes(original) }
        val expected = MotionSpan(still.size.toLong(), -1L, still.size.toLong() + video.size)
        assertEquals(expected, file.inputStream().use { MotionPhoto.spanOf(it.channel) })
        val span = requireNotNull(MotionPhoto.forUpload(file))
        assertEquals(expected, span)
        val pair = PhotoArchive.splitMotion(file, span)
        assertArrayEquals(still, pair.image.readBytes())
        assertArrayEquals(video, pair.video.readBytes())
        assertArrayEquals(original, file.readBytes())
    }

    @Test
    fun jpegWithoutXmpExcludesStabilizationAndHuaweiFooter() {
        val extra = ByteArray(32) { 1 } + byteArrayOf(32, 0, 0, 0)
        checkSplit(jpeg, movie, extra + footer(movie.size + extra.size))
    }

    @Test
    fun cachedStillIsUpgradedToOneLiveUploadWithoutChangingTheSource() = runBlocking {
        val combined = jpeg + movie + footer(movie.size)
        val source = folder.newFile("image.jpg").apply { writeBytes(combined) }
        val cached = ExportBundle(
            directory = folder.root, kind = PhotoKind.Image, image = source, video = null, thumbnail = null,
            imageFilename = "IMG_001.jpg", videoFilename = null, imageType = "image/jpeg", videoType = null,
            width = 120, height = 160, duration = null, takenAt = 123L, contentId = null,
            latitude = null, longitude = null,
        )
        val live = PhotoArchive.upgradeCachedMotion(cached)
        assertEquals(PhotoKind.Live, live.kind)
        assertEquals("IMG_001.mp4", live.videoFilename)
        assertEquals("video/mp4", live.videoType)
        assertEquals(cached.takenAt, live.takenAt)
        assertArrayEquals(jpeg, requireNotNull(live.image).readBytes())
        assertArrayEquals(movie, requireNotNull(live.video).readBytes())
        assertArrayEquals(combined, source.readBytes())
        assertEquals(live, PhotoArchive.upgradeCachedMotion(live))
    }

    @Test
    fun jpegWithNoLengthOrDifferentLengthUsesActualMovieBoundary() {
        checkSplit(jpeg, movie, byteArrayOf())
        checkSplit(jpeg, movie, footer(movie.size + 15))
    }

    @Test
    fun jpegAlignmentPaddingBelongsToNeitherFile() = runBlocking {
        val padded = jpeg + ByteArray(16)
        val file = folder.newFile().apply { writeBytes(padded + movie + footer(movie.size)) }
        val span = requireNotNull(MotionPhoto.forUpload(file))
        val split = PhotoArchive.splitMotion(file, span)
        assertArrayEquals(jpeg, split.image.readBytes())
        assertArrayEquals(movie, split.video.readBytes())
    }

    @Test
    fun jpegEndAcrossBufferBoundaryAndMovieWithLargeBoxSizes() {
        val still = jpeg.copyOf(6) + ByteArray(65535) + byteArrayOf(-1, -39)
        val largeMdat = ByteBuffer.allocate(32).putInt(1).put("mdat".toByteArray()).putLong(32L).array()
        checkSplit(still, ftyp + track("vide") + largeMdat, byteArrayOf())
    }

    @Test
    fun heicPrimaryFtypIsNotTheMovie() {
        val heic = box("ftyp", "heic".toByteArray() + ByteArray(4)) + box("mdat", ByteArray(48))
        assertNull(MotionPhoto.spanOf(folder.newFile().apply { writeBytes(heic) }))
        checkSplit(heic, movie, footer(movie.size))
        checkSplit(heic, movie, byteArrayOf())
    }

    @Test
    fun missingVideoWithLiveFooterFailsInsteadOfUploadingAStill() {
        val file = folder.newFile().apply { writeBytes(jpeg + movie.copyOf(movie.size - 1) + footer(movie.size)) }
        assertNull(MotionPhoto.spanOf(file))
        assertThrows(ArchiveException::class.java) { MotionPhoto.forUpload(file) }
    }

    @Test
    fun stillsAndAudioOnlyClipsDoNotBecomeMotionPhotos() {
        val fakeHeader = ByteBuffer.allocate(16).putInt(1).put("ftyp".toByteArray()).putLong(Long.MAX_VALUE).array()
        for (data in listOf(ByteArray(80), fakeHeader + movie, ftyp + mdat, ftyp + track("soun") + mdat)) {
            val file = folder.newFile().apply { writeBytes(jpeg + data) }
            assertNull(MotionPhoto.forUpload(file))
        }
    }
}
