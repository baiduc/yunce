package com.yunce.photo.media

import android.graphics.Bitmap
import android.graphics.ImageDecoder
import android.os.Build
import com.yunce.photo.model.ArchiveException
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.InputStream
import java.io.OutputStream
import java.nio.channels.FileChannel
import kotlin.math.max

/** 图片和视频的结束位置均不包含在对应文件中。 */
data class MotionSpan(val start: Long, val presentationUs: Long, val videoEnd: Long, val imageEnd: Long = start)

object MotionPhoto {
    private const val HEADER_LIMIT = 4 * 1024 * 1024

    fun spanOf(file: File): MotionSpan? = file.inputStream().use { spanOf(it.channel) }

    internal fun forUpload(file: File): MotionSpan? = file.inputStream().use {
        spanOf(it.channel, failOnBrokenMotion = true)
    }

    /** 选择页从原件的文件描述符读取，上传时用同一套规则验证内嵌视频。 */
    internal fun spanOf(channel: FileChannel, failOnBrokenMotion: Boolean = false): MotionSpan? {
        val size = channel.size()
        if (size < 32) return null
        val head = channel.readAt(0, 12) ?: return null
        val jpeg = head[0] == 0xFF.toByte() && head[1] == 0xD8.toByte()
        if (!jpeg && String(head, 4, 4, Charsets.US_ASCII) != "ftyp") return null
        val appended = AppendedVideo(channel, size)
        appended.fromFooter(jpeg)?.let { return it }
        val span = if (jpeg) {
            jpegSpan(channel, size, appended)
        } else if (appended.liveLength != null) {
            appended.afterHeif()
        } else {
            val data = channel.readAt(0, minOf(size, HEADER_LIMIT.toLong()).toInt()) ?: return null
            parseSpan(channel, size, data) ?: appended.afterHeif()
        }
        if (span == null && failOnBrokenMotion && appended.liveLength != null) {
            throw ArchiveException("识别到动态照片，但无法提取完整视频。请检查手机相册中的原件后重试。")
        }
        return span
    }

    private fun jpegSpan(channel: FileChannel, size: Long, appended: AppendedVideo): MotionSpan? {
        // 从 APP1 读标准 XMP。若没有标准目录，再检查主图之后的内容。
        var position = 2L
        var remainingMarkers = 1024
        while (position < HEADER_LIMIT && position + 4 <= size && remainingMarkers-- > 0) {
            val segment = channel.readAt(position, 4) ?: return null
            if (segment[0] != 0xFF.toByte()) return null
            val marker = segment[1].toInt() and 0xFF
            when (marker) {
                0xD9 -> return appended.afterJpeg(position)
                0xFF -> { // 标记之前允许有填充字节。
                    position++
                    continue
                }
                0x01, in 0xD0..0xD7 -> {
                    position += 2
                    continue
                }
            }
            val length = ((segment[2].toInt() and 0xFF) shl 8) or (segment[3].toInt() and 0xFF)
            if (length < 2 || position + 2 + length > size) return null
            if (marker == 0xDA) return appended.afterJpeg(position + 2 + length)
            if (marker == 0xE1 && appended.liveLength == null) {
                val data = channel.readAt(position + 4, length - 2) ?: return null
                parseSpan(channel, size, data)?.let { return it }
            }
            position += 2 + length
        }
        return null
    }

    private fun parseSpan(channel: FileChannel, size: Long, data: ByteArray): MotionSpan? {
        val text = String(data, Charsets.ISO_8859_1)
        val motion = text.contains("MotionPhoto=\"1\"") || text.contains("MicroVideo=\"1\"")
        if (!motion) return null
        val presentation = Regex("""MotionPhotoPresentationTimestampUs="(-?\d+)"""")
            .find(text)?.groupValues?.get(1)?.toLongOrNull() ?: -1L
        val items = parseItems(text)
        if (items.isNotEmpty()) {
            var fromEnd = 0L
            for (item in items.asReversed()) {
                if (item.length !in 0..(size - fromEnd)) return null
                if (item.mime.startsWith("video/") && item.length > 0) {
                    val end = size - fromEnd
                    val start = end - item.length
                    if (hasFtyp(channel, size, start)) {
                        val mpvd = start >= 8 && channel.readAt(start - 4, 4)?.toString(Charsets.US_ASCII) == "mpvd"
                        return MotionSpan(start, presentation, end, if (mpvd) start - 8 else start)
                    }
                    break
                }
                fromEnd += item.length
                if (item.padding !in 0..(size - fromEnd)) return null
                fromEnd += item.padding
            }
        }
        val micro = Regex("""MicroVideoOffset="(\d+)"""")
            .find(text)?.groupValues?.get(1)?.toLongOrNull()
        if (micro != null && text.contains("MicroVideo=\"1\"") && micro in 1 until size) {
            val start = size - micro
            if (hasFtyp(channel, size, start)) return MotionSpan(start, presentation, size)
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

    fun displayName(name: String): String {
        val stem = name.substringBeforeLast('.').trim().ifBlank { "云册" }
        return if (stem.endsWith("MP")) "$stem.jpg" else "${stem}_MP.jpg"
    }

    /** 只在本次保存的临时目录里组装和校验，成功后调用方才写入相册。 */
    internal suspend fun assemble(
        jpeg: File,
        video: File,
        work: File,
        timestampUs: Long,
        convertToMp4: suspend (File, File) -> Unit,
    ): File {
        val mp4 = if (isMp4(video)) video else File(work, "paired.mp4").also {
            convertToMp4(video, it)
            if (!it.isFile || !isMp4(it)) throw ArchiveException("实况视频转换失败，未写入相册。")
        }
        val videoLength = mp4.length()
        if (videoLength <= 32) throw ArchiveException("实况视频不完整，未写入相册。")
        val dest = File(work, "motion.jpg")
        val app1 = app1Segment(xmpPacket(videoLength, timestampUs))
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
        val videoStart = dest.length()
        val copied = FileOutputStream(dest, true).use { output ->
            mp4.inputStream().use { it.copyTo(output, 256 * 1024) }
        }
        if (copied != videoLength || spanOf(dest) != MotionSpan(videoStart, timestampUs, dest.length())) {
            throw ArchiveException("实况图合成不完整，未写入相册。")
        }
        return dest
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

    private fun hasFtyp(channel: FileChannel, size: Long, offset: Long): Boolean {
        if (offset !in 1..(size - 12)) return false
        val type = channel.readAt(offset + 4, 4) ?: return false
        return String(type, Charsets.US_ASCII) == "ftyp"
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
        if (Build.VERSION.SDK_INT >= 28) {
            try {
                return decodeWithImageDecoder(source)
            } catch (_: java.io.IOException) {
                // 部分 HEIC 在系统 ImageDecoder 解码失败时仍可通过预览用的 BitmapFactory 读取。
            }
        }
        return decodePreview(source, 8000) ?: throw ArchiveException("这台手机无法读取实况静图，未写入相册。")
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
