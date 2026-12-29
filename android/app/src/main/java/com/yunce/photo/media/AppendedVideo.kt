package com.yunce.photo.media

import java.nio.ByteBuffer
import java.nio.channels.FileChannel

internal fun FileChannel.readAt(offset: Long, count: Int): ByteArray? {
    val buffer = ByteBuffer.allocate(count)
    while (buffer.hasRemaining()) {
        if (read(buffer, offset + buffer.position()) <= 0) return null
    }
    return buffer.array()
}

/** 华为动态照片的 LIVE_ 长度还可能包含防抖数据，不能将整个尾段当作视频。 */
internal class AppendedVideo(private val channel: FileChannel, private val size: Long) {
    private val tailSize = minOf(size, 128L).toInt()
    private val tail = channel.readAt(size - tailSize, tailSize) ?: byteArrayOf()
    val liveLength = footer.find(tail.toString(Charsets.ISO_8859_1))?.groupValues?.get(1)?.toLongOrNull()

    fun fromFooter(jpeg: Boolean): MotionSpan? {
        val length = liveLength?.takeIf { it in 1 until size } ?: return null
        // 常见布局是视频、可选防抖数据、三个 20 字节字段，长度包含第一个字段。
        val start = size - length - 40
        if (start < 2 || jpeg && !isEoi(start)) return null
        return videoAt(start, size - 40)
    }

    /** XMP 和尾标都无法定位时，只检查 JPEG 主图结束后的内容，不在 EXIF 缩略图中找视频。 */
    fun afterJpeg(scanStart: Long): MotionSpan? {
        if (tail.size < 2 || isEoi(size)) return null
        val buffer = ByteBuffer.allocate(64 * 1024)
        val bytes = buffer.array()
        var position = scanStart
        var previousFF = false
        var candidates = 0
        while (position < size - 32 && position < 64L * 1024 * 1024) {
            buffer.clear()
            val count = channel.read(buffer, position)
            if (count <= 0) return null
            for (i in 0 until count) {
                val value = bytes[i].toInt() and 0xFF
                if (previousFF && value == 0xD9) {
                    // 多张 JPEG 连在一起时，保留视频之前的辅助图（例如增益图）。
                    val imageEnd = position + i + 1
                    videoAt(imageEnd, size)?.let { return it }
                    afterPadding(imageEnd)?.let { return it }
                    if (++candidates >= 32) return null
                }
                previousFF = value == 0xFF
            }
            position += count
        }
        return null
    }

    private fun afterPadding(imageEnd: Long): MotionSpan? {
        // 有些文件会在 JPEG 和视频之间填零。只接受对齐字节，避免把无关附件配成实况。
        val data = channel.readAt(imageEnd, minOf(4096L, size - imageEnd).toInt()) ?: return null
        val type = data.indexOf('f'.code.toByte())
        if (type <= 4 || (0 until type - 4).any { data[it] != 0.toByte() }) return null
        return videoAt(imageEnd + type - 4, size, imageEnd)
    }

    /** HEIF 原图本身也有 ftyp，按顶层 box 跳过图片数据，避免将其误判成视频。 */
    fun afterHeif(): MotionSpan? {
        var position = 0L
        repeat(256) {
            val box = boxAt(position, size) ?: return null
            if (position > 0) {
                when (box.type) {
                    "ftyp" -> return videoAt(position, size)
                    "mpvd" -> return videoAt(box.payload, box.end, position)
                }
            }
            position = box.end
        }
        return null
    }

    private fun isEoi(end: Long): Boolean {
        val bytes = if (end == size) tail else channel.readAt(end - 2, 2) ?: return false
        return bytes[bytes.size - 2] == 0xFF.toByte() && bytes.last() == 0xD9.toByte()
    }

    private data class Box(val type: String, val payload: Long, val end: Long)

    private fun boxAt(start: Long, limit: Long): Box? {
        if (start < 0 || limit - start < 8) return null
        val head = channel.readAt(start, 8) ?: return null
        val type = String(head, 4, 4, Charsets.ISO_8859_1)
        var length = ByteBuffer.wrap(head).int.toLong() and 0xffffffffL
        var header = 8L
        if (length == 1L) {
            if (limit - start < 16) return null
            length = ByteBuffer.wrap(channel.readAt(start + 8, 8) ?: return null).long
            header = 16L
        }
        if (length < header || length > limit - start) return null
        return Box(type, start + header, start + length)
    }

    private fun videoAt(start: Long, limit: Long, imageEnd: Long = start): MotionSpan? {
        val ftyp = boxAt(start, limit) ?: return null
        if (ftyp.type != "ftyp" || ftyp.end - ftyp.payload !in 8L..4096L) return null
        var position = ftyp.end
        var track = false
        var samples = false
        var boxes = 0
        while (++boxes <= 512) {
            val box = boxAt(position, limit) ?: break
            when (box.type) {
                "moov" -> track = hasVideoTrack(box, "trak")
                "mdat" -> if (box.payload < box.end) samples = true
                "free", "skip", "wide", "uuid", "moof", "sidx", "mfra", "meta", "styp", "prft", "emsg", "pdin" -> Unit
                else -> break
            }
            position = box.end
        }
        return if (track && samples) MotionSpan(start, -1L, position, imageEnd) else null
    }

    private fun hasVideoTrack(parent: Box, target: String): Boolean {
        var position = parent.payload
        repeat(256) {
            val child = boxAt(position, parent.end) ?: return false
            if (child.type == target) {
                val matches = when (target) {
                    "trak" -> hasVideoTrack(child, "mdia")
                    "mdia" -> hasVideoTrack(child, "hdlr")
                    else -> child.end - child.payload >= 12 &&
                        channel.readAt(child.payload + 8, 4)?.toString(Charsets.US_ASCII) == "vide"
                }
                if (matches) return true
            }
            position = child.end
        }
        return false
    }

    private companion object {
        val footer = Regex("""LIVE_(\d{1,18})[\x00\s]*$""")
    }
}
