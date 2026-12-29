package com.yunce.photo.media

import java.nio.ByteBuffer
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class MotionPhotoDetectionTest {
    @get:Rule val folder = TemporaryFolder()

    private fun box(type: String, data: ByteArray) = ByteBuffer.allocate(8 + data.size)
        .putInt(8 + data.size).put(type.toByteArray()).put(data).array()

    private val clip = box("ftyp", "isom".toByteArray() + ByteArray(4) + "mp42".toByteArray()) +
        box("mdat", ByteArray(32))

    private fun directory(mime: String = "image/jpeg", padding: Int = 0) = """
        <rdf:Description xmlns:GCamera="http://ns.google.com/photos/1.0/camera/"
            xmlns:Container="http://ns.google.com/photos/1.0/container/"
            xmlns:Item="http://ns.google.com/photos/1.0/container/item/"
            GCamera:MotionPhoto="1" GCamera:MotionPhotoPresentationTimestampUs="375000">
          <Container:Directory><rdf:Seq>
            <rdf:li rdf:parseType="Resource">
              <Container:Item Item:Mime="$mime" Item:Semantic="Primary" Item:Padding="$padding"/>
            </rdf:li>
            <rdf:li rdf:parseType="Resource">
              <Container:Item Item:Mime="video/mp4" Item:Semantic="MotionPhoto" Item:Length="${clip.size}"/>
            </rdf:li>
          </rdf:Seq></Container:Directory>
        </rdf:Description>
    """.trimIndent()

    private fun xmp(description: String) = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        $description
        </rdf:RDF></x:xmpmeta>
    """.trimIndent().toByteArray()

    private fun jpeg(description: String? = null): ByteArray {
        val app1 = if (description == null) byteArrayOf() else {
            val data = "http://ns.adobe.com/xap/1.0/\u0000".toByteArray() + xmp(description)
            val size = 2 + data.size
            byteArrayOf(-1, -31, (size shr 8).toByte(), size.toByte()) + data
        }
        return byteArrayOf(-1, -40) + app1 + byteArrayOf(-1, -38, 0, 2) + ByteArray(64) + byteArrayOf(-1, -39)
    }

    private fun checkDetection(bytes: ByteArray, expected: MotionSpan?) {
        val file = folder.newFile().apply { writeBytes(bytes) }
        assertEquals(expected, file.inputStream().use { MotionPhoto.spanOf(it.channel) })
        assertEquals(expected, MotionPhoto.spanOf(file))
    }

    @Test
    fun jpegDirectoryLocatesAppendedVideo() {
        val still = jpeg(directory())
        checkDetection(still + clip, MotionSpan(still.size.toLong(), 375_000L, still.size.toLong() + clip.size))
    }

    @Test
    fun jpegSkipsOtherMetadataAndFillBytesBeforeXmp() {
        val source = jpeg(directory())
        val prefix = byteArrayOf(-1, -32, 0, 4, 1, 2, -1, -31, 0, 4, 3, 4, -1)
        val still = source.copyOfRange(0, 2) + prefix + source.copyOfRange(2, source.size)
        checkDetection(still + clip, MotionSpan(still.size.toLong(), 375_000L, still.size.toLong() + clip.size))
    }

    @Test
    fun legacyMicroVideoOffsetCountsFromEndOfFile() {
        val still = jpeg("""<rdf:Description xmlns:GCamera="http://ns.google.com/photos/1.0/camera/"
            GCamera:MicroVideo="1" GCamera:MicroVideoOffset="${clip.size}"/>""")
        checkDetection(still + clip, MotionSpan(still.size.toLong(), -1L, still.size.toLong() + clip.size))
    }

    @Test
    fun leftoverMetadataCannotIdentifyAStrippedOrTruncatedVideo() {
        val still = jpeg(directory())
        checkDetection(still, null)
        checkDetection(still + clip.copyOf(8), null)
        checkDetection(still + clip.copyOf(clip.size - 1), null)
        checkDetection(still + ByteArray(clip.size), null)
    }

    @Test
    fun ordinaryJpegAndPngHaveNoMotion() {
        checkDetection(jpeg(), null)
        checkDetection(byteArrayOf(-119, 80, 78, 71, 13, 10, 26, 10) + ByteArray(64), null)
    }

    @Test
    fun heicVideoStartsAfterTheMpvdHeader() {
        val still = box("ftyp", "heic".toByteArray() + ByteArray(4) + "mif1".toByteArray()) +
            box("mdat", xmp(directory("image/heic", padding = 8)))
        checkDetection(still + box("mpvd", clip), MotionSpan(still.size + 8L, 375_000L, still.size + 8L + clip.size, still.size.toLong()))
    }
}
