package com.yunce.photo.media

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ImageDecoder
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMuxer
import android.os.Build
import com.yunce.photo.model.ArchiveException
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.InputStream
import java.io.OutputStream
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import kotlin.math.max

data class MotionSpan(val start: Long, val presentationUs: Long)

object MotionPhoto {
    fun spanOf(file: File): MotionSpan? {
        val size = file.length()
        if (size < 32) return null
        val scan = minOf(size, 4L * 1024 * 1024).toInt()
        val bytes = ByteArray(scan)
        var filled = 0
        file.inputStream().use { input ->
            while (filled < scan) {
                val read = input.read(bytes, filled, scan - filled)
                if (read < 0) break
                filled += read
            }
        }
        val text = String(bytes, 0, filled, Charsets.ISO_8859_1)
        val motion = text.contains("MotionPhoto=\"1\"") || text.contains("MicroVideo=\"1\"")
        if (!motion) return null
        val presentation = Regex("""MotionPhotoPresentationTimestampUs="(\d+)"""")
            .find(text)?.groupValues?.get(1)?.toLongOrNull() ?: 0L
        val items = parseItems(text)
        if (items.isNotEmpty()) {
            var fromEnd = 0L
            var videoStart: Long? = null
            for (item in items.asReversed()) {
                if (item.mime.startsWith("video/") && videoStart == null && item.length > 0) {
                    videoStart = size - fromEnd - item.length
                }
                if (item.length > 0) fromEnd += item.length
                fromEnd += item.padding
            }
            if (videoStart != null && videoStart in 1 until size && hasFtyp(file, videoStart)) {
                return MotionSpan(videoStart, presentation)
            }
        }
        val micro = Regex("""MicroVideoOffset="(\d+)"""")
            .find(text)?.groupValues?.get(1)?.toLongOrNull()
        if (micro != null && text.contains("MicroVideo=\"1\"") && micro in 1 until size) {
            val start = size - micro
            if (hasFtyp(file, start)) return MotionSpan(start, presentation)
        }
        return null
    }

    fun isJpeg(file: File): Boolean {
        val head = head(file, 2)
        return head.size >= 2 && head[0] == 0xFF.toByte() && head[1] == 0xD8.toByte()
    }

    fun isMp4(file: File): Boolean {
        val header = head(file, 12)
        if (header.size != 12) return false
        val brand = String(header, 8, 4, Charsets.ISO_8859_1)
        // QuickTime MOV 也有 ftyp，不能直接当作 MP4 嵌入。
        return String(header, 4, 4, Charsets.ISO_8859_1) == "ftyp" &&
            (brand.startsWith("iso") || brand.startsWith("mp4") || brand in setOf("avc1", "M4V ", "MSNV"))
    }

    fun isHeif(file: File): Boolean {
        val head = String(head(file, 32), Charsets.ISO_8859_1)
        if (!head.contains("ftyp")) return false
        return listOf("heic", "heix", "heif", "mif1", "avif", "avis").any { head.contains(it) }
    }

    fun write(jpeg: File, mp4: File, dest: File, timestampUs: Long) {
        val app1 = app1Segment(xmpPacket(mp4.length(), timestampUs))
        FileInputStream(jpeg).buffered(128 * 1024).use { input ->
            FileOutputStream(dest).buffered(128 * 1024).use { output ->
                val soi = ByteArray(2)
                readFully(input, soi)
                if (soi[0] != 0xFF.toByte() || soi[1] != 0xD8.toByte()) {
                    throw ArchiveException("静图不是 JPEG，没法封装成动态照片。")
                }
                output.write(soi)
                output.write(app1)
                copyJpegRest(input, output)
            }
        }
        FileOutputStream(dest, true).use { output ->
            mp4.inputStream().use { it.copyTo(output, 256 * 1024) }
        }
    }

    fun decodeToJpeg(source: File, dest: File) {
        val bitmap = decodeBitmap(source)
        try {
            dest.outputStream().use { stream ->
                if (!bitmap.compress(Bitmap.CompressFormat.JPEG, 95, stream)) {
                    throw ArchiveException("静图转成 JPEG 失败。")
                }
            }
        } finally {
            bitmap.recycle()
        }
    }

    fun remuxMp4(input: File, output: File): Boolean {
        val extractor = MediaExtractor()
        var muxer: MediaMuxer? = null
        var started = false
        return try {
            extractor.setDataSource(input.absolutePath)
            val created = MediaMuxer(output.absolutePath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            muxer = created
            val map = HashMap<Int, Int>()
            var rotation = 0
            var hasVideo = false
            var capacity = 4 * 1024 * 1024
            for (index in 0 until extractor.trackCount) {
                val format = extractor.getTrackFormat(index)
                val mime = format.getString(MediaFormat.KEY_MIME) ?: continue
                if (!mime.startsWith("video/") && !mime.startsWith("audio/")) continue
                if (mime.startsWith("video/")) hasVideo = true
                if (format.containsKey(MediaFormat.KEY_MAX_INPUT_SIZE)) {
                    capacity = max(capacity, format.getInteger(MediaFormat.KEY_MAX_INPUT_SIZE).coerceAtMost(32 * 1024 * 1024))
                }
                extractor.selectTrack(index)
                map[index] = created.addTrack(format)
                if (mime.startsWith("video/") && format.containsKey(MediaFormat.KEY_ROTATION)) {
                    rotation = format.getInteger(MediaFormat.KEY_ROTATION)
                }
            }
            if (!hasVideo) return false
            if (rotation != 0) created.setOrientationHint(rotation)
            created.start()
            started = true
            val buffer = ByteBuffer.allocateDirect(capacity)
            val info = MediaCodec.BufferInfo()
            while (true) {
                buffer.clear()
                info.offset = 0
                info.size = extractor.readSampleData(buffer, 0)
                if (info.size < 0) break
                val target = map[extractor.sampleTrackIndex]
                if (target == null) {
                    extractor.advance()
                    continue
                }
                info.presentationTimeUs = extractor.sampleTime
                info.flags = extractor.sampleFlags
                created.writeSampleData(target, buffer, info)
                extractor.advance()
            }
            created.stop()
            started = false
            output.length() > 32 && isMp4(output)
        } catch (_: Exception) {
            false
        } finally {
            if (started) {
                try {
                    muxer?.stop()
                } catch (_: Exception) {
                }
            }
            try {
                muxer?.release()
            } catch (_: Exception) {
            }
            extractor.release()
        }
    }

    private data class Item(val mime: String, val length: Long, val padding: Long)

    private fun parseItems(text: String): List<Item> {
        val result = mutableListOf<Item>()
        val tags = Regex("""<Container:Item\b([^>]*?)/?>""", RegexOption.IGNORE_CASE)
        for (match in tags.findAll(text)) {
            val body = match.groupValues[1]
            val mime = attribute(body, "Mime") ?: continue
            val length = attribute(body, "Length")?.toLongOrNull() ?: 0L
            val padding = attribute(body, "Padding")?.toLongOrNull() ?: 0L
            result += Item(mime, length, padding)
        }
        return result
    }

    private fun attribute(body: String, name: String): String? {
        return Regex("""(?:Item:|GCamera:|Camera:)$name="([^"]*)"""").find(body)?.groupValues?.get(1)
    }

    private fun hasFtyp(file: File, offset: Long): Boolean {
        if (offset < 0 || offset + 12 > file.length()) return false
        RandomAccessFile(file, "r").use { random ->
            random.seek(offset)
            val head = ByteArray(16)
            val read = random.read(head)
            if (read < 8) return false
            return String(head, 0, read, Charsets.ISO_8859_1).contains("ftyp")
        }
    }

    private fun head(file: File, count: Int): ByteArray {
        val bytes = ByteArray(count)
        val read = file.inputStream().use { it.read(bytes) }
        if (read <= 0) return ByteArray(0)
        return if (read == count) bytes else bytes.copyOf(read)
    }

    private fun xmpPacket(videoLength: Long, timestampUs: Long): ByteArray {
        val xml = """
            <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="YunCe">
             <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about=""
                xmlns:GCamera="http://ns.google.com/photos/1.0/camera/"
                xmlns:Container="http://ns.google.com/photos/1.0/container/"
                xmlns:Item="http://ns.google.com/photos/1.0/container/item/"
                GCamera:MotionPhoto="1"
                GCamera:MotionPhotoVersion="1"
                GCamera:MotionPhotoPresentationTimestampUs="$timestampUs">
               <Container:Directory>
                <rdf:Seq>
                 <rdf:li rdf:parseType="Resource">
                  <Container:Item Item:Mime="image/jpeg" Item:Semantic="Primary" Item:Length="0" Item:Padding="0"/>
                 </rdf:li>
                 <rdf:li rdf:parseType="Resource">
                  <Container:Item Item:Mime="video/mp4" Item:Semantic="MotionPhoto" Item:Length="$videoLength" Item:Padding="0"/>
                 </rdf:li>
                </rdf:Seq>
               </Container:Directory>
              </rdf:Description>
             </rdf:RDF>
            </x:xmpmeta>
        """.trimIndent()
        return xml.toByteArray(Charsets.UTF_8)
    }

    private fun app1Segment(xmp: ByteArray): ByteArray {
        val header = "http://ns.adobe.com/xap/1.0/\u0000".toByteArray(Charsets.US_ASCII)
        val length = 2 + header.size + xmp.size
        if (length > 65535) throw ArchiveException("实况描述太长。")
        val out = ByteArray(2 + length)
        out[0] = 0xFF.toByte()
        out[1] = 0xE1.toByte()
        out[2] = ((length shr 8) and 0xFF).toByte()
        out[3] = (length and 0xFF).toByte()
        System.arraycopy(header, 0, out, 4, header.size)
        System.arraycopy(xmp, 0, out, 4 + header.size, xmp.size)
        return out
    }

    private fun copyJpegRest(input: InputStream, output: OutputStream) {
        while (true) {
            val marker = readMarker(input)
            if (marker == 0xD9) {
                output.write(0xFF)
                output.write(0xD9)
                return
            }
            if (marker == 0xDA) {
                output.write(0xFF)
                output.write(marker)
                val length = readU16(input)
                output.write((length shr 8) and 0xFF)
                output.write(length and 0xFF)
                val header = ByteArray(length - 2)
                readFully(input, header)
                output.write(header)
                copyScanUntilEoi(input, output)
                return
            }
            if (marker in 0xD0..0xD7 || marker == 0x01) {
                output.write(0xFF)
                output.write(marker)
                continue
            }
            val length = readU16(input)
            val payload = ByteArray(length - 2)
            readFully(input, payload)
            if (marker == 0xE1 && isXmp(payload)) continue
            output.write(0xFF)
            output.write(marker)
            output.write((length shr 8) and 0xFF)
            output.write(length and 0xFF)
            output.write(payload)
        }
    }

    private fun copyScanUntilEoi(input: InputStream, output: OutputStream) {
        while (true) {
            val byte = input.read()
            if (byte < 0) throw ArchiveException("静图不完整。")
            if (byte != 0xFF) {
                output.write(byte)
                continue
            }
            var next = input.read()
            if (next < 0) throw ArchiveException("静图不完整。")
            while (next == 0xFF) {
                output.write(0xFF)
                next = input.read()
                if (next < 0) throw ArchiveException("静图不完整。")
            }
            if (next == 0x00) {
                output.write(0xFF)
                output.write(0x00)
                continue
            }
            if (next == 0xD9) {
                output.write(0xFF)
                output.write(0xD9)
                return
            }
            output.write(0xFF)
            output.write(next)
        }
    }

    private fun readMarker(input: InputStream): Int {
        val first = input.read()
        if (first < 0) throw ArchiveException("静图不完整。")
        if (first != 0xFF) throw ArchiveException("静图格式无法识别。")
        var second = input.read()
        while (second == 0xFF) {
            second = input.read()
        }
        if (second < 0) throw ArchiveException("静图不完整。")
        return second
    }

    private fun readU16(input: InputStream): Int {
        val high = input.read()
        val low = input.read()
        if (high < 0 || low < 0) throw ArchiveException("静图不完整。")
        val length = (high shl 8) or low
        if (length < 2) throw ArchiveException("静图格式无法识别。")
        return length
    }

    private fun readFully(input: InputStream, bytes: ByteArray) {
        var offset = 0
        while (offset < bytes.size) {
            val read = input.read(bytes, offset, bytes.size - offset)
            if (read < 0) throw ArchiveException("静图不完整。")
            offset += read
        }
    }

    private fun isXmp(payload: ByteArray): Boolean {
        val header = "http://ns.adobe.com/xap/1.0/\u0000".toByteArray(Charsets.US_ASCII)
        if (payload.size < header.size) return false
        return payload.copyOfRange(0, header.size).contentEquals(header)
    }

    private fun decodeBitmap(source: File): Bitmap {
        if (Build.VERSION.SDK_INT >= 28) return decodeWithImageDecoder(source)
        return BitmapFactory.decodeFile(source.path) ?: throw ArchiveException("这台手机解不了这张静图。")
    }

    private fun decodeWithImageDecoder(source: File): Bitmap {
        val decoderSource = ImageDecoder.createSource(source)
        return ImageDecoder.decodeBitmap(decoderSource) { decoder, info, _ ->
            decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
            val width = info.size.width
            val height = info.size.height
            val maxSide = max(width, height)
            if (maxSide > 8000) {
                val scale = 8000.0 / maxSide
                decoder.setTargetSize(
                    (width * scale).toInt().coerceAtLeast(1),
                    (height * scale).toInt().coerceAtLeast(1),
                )
            }
        }
    }
}
