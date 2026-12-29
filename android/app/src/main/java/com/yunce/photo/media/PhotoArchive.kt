package com.yunce.photo.media

import android.content.ContentValues
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.provider.OpenableColumns
import androidx.exifinterface.media.ExifInterface
import com.yunce.photo.model.ArchiveException
import com.yunce.photo.model.CloudPhoto
import com.yunce.photo.model.ExportBundle
import com.yunce.photo.model.PhotoKind
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import java.io.File
import java.io.FileOutputStream
import java.io.RandomAccessFile
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.UUID
import kotlin.coroutines.coroutineContext
import kotlin.math.roundToInt

object PhotoArchive {
    // 只约束会分配大块内存的本机图片处理，避免十份原片同时扫描或解码。
    // 文件复制、网络发送和服务器确认都不持有这个许可。
    private val imageProcessing = Semaphore(3)

    fun previewTitle(context: Context, uri: Uri): String {
        val name = displayName(context, uri)
        if (!name.isNullOrEmpty()) return name
        val mime = context.contentResolver.getType(uri).orEmpty()
        return if (mime.startsWith("video/")) "视频" else "照片"
    }

    suspend fun export(
        context: Context,
        uri: Uri,
        progress: (String, Double) -> Unit,
    ): ExportBundle {
        val directory = File(context.cacheDir, "YunCeExport/${UUID.randomUUID()}")
        directory.mkdirs()
        try {
            val hintedName = displayName(context, uri)
            val hintedMime = context.contentResolver.getType(uri).orEmpty()
            val original = File(directory, "source.bin")
            val phase = if (hintedMime.startsWith("video/")) "正在导出视频" else "正在导出照片"
            copyUri(context, uri, original, phase, 0.05, 0.82, progress)
            if (original.length() <= 0) throw ArchiveException("原文件是空的，已取消上传。")

            // 以原件容器为准，避免把媒体库标为视频的动态照片直接走普通视频分支。
            val mime = when {
                MotionPhoto.isJpeg(original) -> "image/jpeg"
                MotionPhoto.isHeif(original) -> "image/heic"
                hintedMime.startsWith("video/") -> hintedMime
                MotionPhoto.isMp4(original) -> "video/mp4"
                else -> hintedMime.ifEmpty { "application/octet-stream" }
            }
            val isVideo = mime.startsWith("video/")

            var image: File? = null
            var video: File? = null
            var imageName: String? = null
            var videoName: String? = null
            var imageType: String? = null
            var videoType: String? = null
            var contentId: String? = null
            val kind: PhotoKind

            if (isVideo) {
                kind = PhotoKind.Video
                val name = safeName(hintedName, "video.mp4")
                val dest = File(directory, "video." + name.substringAfterLast('.', "mp4"))
                if (original != dest) original.renameTo(dest)
                video = if (dest.exists()) dest else original
                videoName = name
                videoType = mime.ifEmpty { "video/mp4" }
            } else {
                val span = imageProcessing.withPermit { MotionPhoto.forUpload(original) }
                if (span != null) {
                    kind = PhotoKind.Live
                    val pair = splitMotion(original, span, progress)
                    original.delete()
                    image = pair.image
                    video = pair.video
                    imageName = safeName(hintedName, if (MotionPhoto.isJpeg(image)) "photo.jpg" else "photo.heic")
                    videoName = pairedName(imageName)
                    imageType = mime
                    videoType = "video/mp4"
                    contentId = span.presentationUs.takeIf { it >= 0 }?.toString()
                } else {
                    kind = PhotoKind.Image
                    val fallback = if (MotionPhoto.isHeif(original)) "photo.heic" else "photo.jpg"
                    val name = safeName(hintedName, fallback)
                    val dest = File(directory, "image." + name.substringAfterLast('.', "jpg"))
                    if (original.name != dest.name && original.renameTo(dest)) {
                        image = dest
                    } else {
                        image = original
                    }
                    imageName = name
                    imageType = when {
                        MotionPhoto.isJpeg(image) -> "image/jpeg"
                        MotionPhoto.isHeif(image) -> "image/heic"
                        mime.startsWith("image/") -> mime
                        else -> "image/jpeg"
                    }
                }
            }

            if (image != null && image.length() <= 0) throw ArchiveException("原文件是空的，已取消上传。")
            if (video != null && video.length() <= 0) throw ArchiveException("原文件是空的，已取消上传。")

            val located = readLocation(image, video)
            val videoMeta = video?.let { readVideoMeta(it) }
            val taken = sourceDates(context, uri).resolve(hintedName) {
                image?.let(::readExifTime) ?: videoMeta?.takenAt
            }
            val imageSize = image?.let { readImageSize(it) }
            val width: Int
            val height: Int
            if (kind == PhotoKind.Video) {
                width = videoMeta?.width ?: 0
                height = videoMeta?.height ?: 0
            } else {
                width = imageSize?.first ?: videoMeta?.width ?: 0
                height = imageSize?.second ?: videoMeta?.height ?: 0
            }
            val duration = videoMeta?.durationSeconds

            var thumbnail: File? = null
            val originalSize = when (kind) {
                PhotoKind.Video -> video?.length() ?: 0
                else -> image?.length() ?: 0
            }
            if (kind == PhotoKind.Video || originalSize >= 300 * 1024) {
                progress("正在生成预览", 0.94)
                val thumb = File(directory, "thumbnail.webp")
                if (imageProcessing.withPermit { writeThumbnail(image, video, kind, thumb) }) thumbnail = thumb
            }
            progress("正在准备上传", 1.0)
            return ExportBundle(
                directory = directory,
                kind = kind,
                image = image,
                video = video,
                thumbnail = thumbnail,
                imageFilename = imageName,
                videoFilename = videoName,
                imageType = imageType,
                videoType = videoType,
                width = width,
                height = height,
                duration = duration,
                takenAt = taken,
                contentId = contentId,
                latitude = located?.first,
                longitude = located?.second,
            )
        } catch (error: Exception) {
            directory.deleteRecursively()
            throw error
        }
    }

    suspend fun save(context: Context, photo: CloudPhoto, image: File?, video: File?) {
        when (photo.kind) {
            PhotoKind.Image -> {
                val file = image ?: throw ArchiveException("没有读到照片原文件。")
                insert(
                    context = context,
                    source = file,
                    displayName = safeName(photo.imageFilename, "云册.jpg"),
                    mime = photo.imageType ?: "image/jpeg",
                    video = false,
                    takenAt = photo.takenAt ?: photo.createdAt,
                    latitude = photo.latitude,
                    longitude = photo.longitude,
                )
            }
            PhotoKind.Video -> {
                val file = video ?: throw ArchiveException("没有读到照片原文件。")
                insert(
                    context = context,
                    source = file,
                    displayName = safeName(photo.videoFilename, "云册.mp4"),
                    mime = photo.videoType ?: "video/mp4",
                    video = true,
                    takenAt = photo.takenAt ?: photo.createdAt,
                    latitude = photo.latitude,
                    longitude = photo.longitude,
                )
            }
            PhotoKind.Live -> {
                val still = image ?: throw ArchiveException("没有读到照片原文件。")
                val movie = video ?: throw ArchiveException("没有取到实况图的配套视频。")
                val work = File(context.cacheDir, "YunCeExport/save-${UUID.randomUUID()}")
                if (!work.mkdirs()) throw ArchiveException("无法创建实况图临时文件夹，请检查剩余空间。")
                try {
                    val jpeg = File(work, "still.jpg")
                    if (MotionPhoto.isJpeg(still)) {
                        still.copyTo(jpeg)
                    } else {
                        imageProcessing.withPermit { MotionPhoto.decodeToJpeg(still, jpeg) }
                    }
                    stampExif(jpeg, photo)
                    val timestamp = photo.contentId?.toLongOrNull()?.takeIf { it >= 0 } ?: -1L
                    val motion = MotionPhoto.assemble(jpeg, movie, work, timestamp) { source, output ->
                        convertMotionVideo(context, source, output)
                    }
                    coroutineContext.ensureActive()
                    val name = MotionPhoto.displayName(safeName(photo.imageFilename, "云册.jpg"))
                    insert(
                        context, motion, name, "image/jpeg", false,
                        photo.takenAt ?: photo.createdAt, photo.latitude, photo.longitude,
                        rewriteExif = false,
                    )
                } finally {
                    work.deleteRecursively()
                }
            }
        }
    }

    private suspend fun copyUri(
        context: Context,
        uri: Uri,
        dest: File,
        phase: String,
        start: Double,
        end: Double,
        progress: (String, Double) -> Unit,
    ) {
        val length = contentLength(context, uri)
        progress(phase, start)
        context.contentResolver.openInputStream(uri)?.use { input ->
            dest.outputStream().use { output ->
                val buffer = ByteArray(1024 * 1024)
                var sent = 0L
                var lastReport = 0L
                while (true) {
                    coroutineContext.ensureActive()
                    val read = input.read(buffer)
                    if (read < 0) break
                    output.write(buffer, 0, read)
                    sent += read
                    val now = android.os.SystemClock.elapsedRealtime()
                    if (length > 0 && (sent == length || now - lastReport >= 100)) {
                        lastReport = now
                        val fraction = (sent.toDouble() / length).coerceIn(0.0, 1.0)
                        progress(phase, start + (end - start) * fraction)
                    }
                }
                if (length > 0 && sent != length) throw ArchiveException("原文件读取不完整，请重试。")
            }
        } ?: throw ArchiveException("在相册里找不到这张照片。请允许云册访问照片后再试。")
    }

    private fun pairedName(name: String) = (name.substringBeforeLast('.') + ".mp4")
        .takeUnless { it == name } ?: "paired.mp4"

    internal data class MotionPair(val image: File, val video: File)

    internal suspend fun splitMotion(
        original: File,
        span: MotionSpan,
        progress: (String, Double) -> Unit = { _, _ -> },
    ): MotionPair {
        if (span.imageEnd !in 1..span.start || span.start >= span.videoEnd || span.videoEnd > original.length()) {
            throw ArchiveException("动态照片原片读取不完整。")
        }
        val ext = if (MotionPhoto.isJpeg(original)) ".jpg" else ".heic"
        val still = File.createTempFile("still-", ext, original.parentFile)
        var movie: File? = null
        try {
            progress("正在导出实况静图", 0.84)
            copyRange(original, 0, span.imageEnd, still)
            progress("正在导出实况视频", 0.9)
            movie = File.createTempFile("motion-", ".mp4", original.parentFile)
            copyRange(original, span.start, span.videoEnd, movie)
            return MotionPair(still, movie)
        } catch (error: Exception) {
            still.delete()
            movie?.delete()
            throw error
        }
    }

    /** 旧版队列可能已把整张华为动态照片当成静图缓存。保留原件直到新清单写入成功。 */
    internal suspend fun upgradeCachedMotion(bundle: ExportBundle): ExportBundle {
        val original = bundle.image?.takeIf { bundle.kind == PhotoKind.Image } ?: return bundle
        val span = imageProcessing.withPermit { MotionPhoto.forUpload(original) } ?: return bundle
        val pair = splitMotion(original, span)
        try {
            val meta = readVideoMeta(pair.video)
            return bundle.copy(
                kind = PhotoKind.Live,
                image = pair.image,
                video = pair.video,
                videoFilename = pairedName(bundle.imageFilename ?: "photo.jpg"),
                videoType = "video/mp4",
                contentId = span.presentationUs.takeIf { it >= 0 }?.toString(),
                duration = meta?.durationSeconds,
                takenAt = bundle.takenAt ?: meta?.takenAt,
            )
        } catch (error: Exception) {
            pair.image.delete()
            pair.video.delete()
            throw error
        }
    }

    private suspend fun copyRange(source: File, start: Long, end: Long, dest: File) {
        RandomAccessFile(source, "r").use { input ->
            FileOutputStream(dest).use { output ->
                input.seek(start)
                val buffer = ByteArray(1024 * 1024)
                var left = end - start
                while (left > 0) {
                    coroutineContext.ensureActive()
                    val read = input.read(buffer, 0, minOf(buffer.size.toLong(), left).toInt())
                    if (read <= 0) throw ArchiveException("动态照片原片读取不完整")
                    output.write(buffer, 0, read)
                    left -= read
                }
            }
        }
    }

    private fun contentLength(context: Context, uri: Uri): Long {
        context.contentResolver.query(uri, arrayOf(OpenableColumns.SIZE), null, null, null)?.use { cursor ->
            if (cursor.moveToFirst()) {
                val index = cursor.getColumnIndex(OpenableColumns.SIZE)
                if (index >= 0 && !cursor.isNull(index)) return cursor.getLong(index)
            }
        }
        return -1
    }

    private fun displayName(context: Context, uri: Uri): String? {
        context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
            if (cursor.moveToFirst()) {
                val index = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (index >= 0) return cursor.getString(index)
            }
        }
        return null
    }

    private fun safeName(raw: String?, fallback: String): String {
        val name = raw?.substringAfterLast('/')?.substringAfterLast('\\')?.trim().orEmpty()
        if (name.isEmpty() || name == "." || name == "..") return fallback
        return name.replace("/", "_").replace(":", "_")
    }

    private data class VideoMeta(val width: Int, val height: Int, val durationSeconds: Double?, val takenAt: Long?)

    private fun readVideoMeta(file: File): VideoMeta? = try {
        val retriever = MediaMetadataRetriever()
        try {
            retriever.setDataSource(file.absolutePath)
            val durationMs = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull()
            var width = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.toIntOrNull() ?: 0
            var height = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.toIntOrNull() ?: 0
            val rotation = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)?.toIntOrNull() ?: 0
            if (rotation == 90 || rotation == 270) {
                val swap = width
                width = height
                height = swap
            }
            val takenAt = MediaTime.fromVideo(retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DATE))
            VideoMeta(width, height, durationMs?.let { it / 1000.0 }, takenAt)
        } finally {
            retriever.release()
        }
    } catch (_: Exception) {
        // 元数据服务不可用时也保留已经校验、拆分好的视频。
        null
    }

    private fun readImageSize(file: File): Pair<Int, Int>? {
        val options = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(file.path, options)
        var width = options.outWidth
        var height = options.outHeight
        if (width <= 0 || height <= 0) {
            try {
                val exif = ExifInterface(file)
                width = exif.getAttributeInt(ExifInterface.TAG_IMAGE_WIDTH, 0)
                height = exif.getAttributeInt(ExifInterface.TAG_IMAGE_LENGTH, 0)
            } catch (_: Exception) {
            }
        }
        if (width <= 0 || height <= 0) return null
        val orientation = try {
            ExifInterface(file).getAttributeInt(ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL)
        } catch (_: Exception) {
            ExifInterface.ORIENTATION_NORMAL
        }
        if (orientation == ExifInterface.ORIENTATION_ROTATE_90 || orientation == ExifInterface.ORIENTATION_ROTATE_270) {
            return height to width
        }
        return width to height
    }

    // 旧版队列可能已经缓存了原片，但没有记录时间。临时副本的修改时间是导出时间，不能用于排序。
    internal fun recoverTime(context: Context, uri: Uri, bundle: ExportBundle): ExportBundle {
        if (bundle.takenAt != null) return bundle
        val taken = sourceDates(context, uri).resolve(bundle.imageFilename ?: bundle.videoFilename) {
            bundle.image?.let(::readExifTime) ?: bundle.video?.let { readVideoMeta(it)?.takenAt }
        }
        return bundle.copy(takenAt = taken)
    }

    private fun sourceDates(context: Context, uri: Uri): MediaDates {
        val taken = MediaStore.MediaColumns.DATE_TAKEN
        val modified = MediaStore.MediaColumns.DATE_MODIFIED
        val added = MediaStore.MediaColumns.DATE_ADDED
        fun query(vararg columns: String): MediaDates? = try {
            context.contentResolver.query(uri, columns, null, null, null)?.use { cursor ->
                if (!cursor.moveToFirst()) return@use MediaDates()
                fun value(column: String): Long? {
                    val index = cursor.getColumnIndex(column)
                    if (index < 0 || cursor.isNull(index)) return null
                    return cursor.getString(index)?.toLongOrNull()
                }
                MediaDates(value(taken), value(modified), value(added))
            }
        } catch (_: Exception) {
            null
        }
        // 个别媒体提供方会拒绝包含不支持字段的整个查询。
        return query(taken, modified, added) ?: MediaDates(
            query(taken)?.takenMillis,
            query(modified)?.modifiedSeconds,
            query(added)?.addedSeconds,
        )
    }

    private fun readExifTime(image: File): Long? {
        return try {
            val exif = ExifInterface(image)
            fun read(tag: String, offset: String) = MediaTime.fromExif(exif.getAttribute(tag), exif.getAttribute(offset))
            read(ExifInterface.TAG_DATETIME_ORIGINAL, ExifInterface.TAG_OFFSET_TIME_ORIGINAL)
                ?: read(ExifInterface.TAG_DATETIME_DIGITIZED, ExifInterface.TAG_OFFSET_TIME_DIGITIZED)
                ?: read(ExifInterface.TAG_DATETIME, ExifInterface.TAG_OFFSET_TIME)
        } catch (_: Exception) {
            null
        }
    }

    private fun readLocation(image: File?, video: File?): Pair<Double, Double>? {
        if (image != null) {
            try {
                val exif = ExifInterface(image)
                val latLong = exif.latLong
                if (latLong != null && valid(latLong[0], latLong[1])) return latLong[0] to latLong[1]
            } catch (_: Exception) {
            }
        }
        if (video != null) {
            val retriever = MediaMetadataRetriever()
            try {
                retriever.setDataSource(video.absolutePath)
                val raw = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_LOCATION)
                val parsed = raw?.let { iso6709(it) }
                if (parsed != null) return parsed
            } catch (_: Exception) {
            } finally {
                retriever.release()
            }
        }
        return null
    }

    private fun iso6709(raw: String): Pair<Double, Double>? {
        val match = Regex("""^([+-]\d+(?:\.\d+)?)([+-]\d+(?:\.\d+)?)""").find(raw.trim()) ?: return null
        val latitude = match.groupValues[1].toDoubleOrNull() ?: return null
        val longitude = match.groupValues[2].toDoubleOrNull() ?: return null
        if (!valid(latitude, longitude)) return null
        return latitude to longitude
    }

    private fun valid(latitude: Double, longitude: Double): Boolean {
        return latitude in -90.0..90.0 && longitude in -180.0..180.0
    }

    private fun writeThumbnail(image: File?, video: File?, kind: PhotoKind, dest: File): Boolean {
        val bitmap = if (kind == PhotoKind.Video && video != null) {
            val retriever = MediaMetadataRetriever()
            try {
                retriever.setDataSource(video.absolutePath)
                if (Build.VERSION.SDK_INT >= 27) {
                    retriever.getScaledFrameAtTime(-1L, MediaMetadataRetriever.OPTION_CLOSEST_SYNC, 768, 768)
                } else {
                    retriever.getFrameAtTime(-1L)
                }
            } catch (_: Exception) {
                null
            } finally {
                retriever.release()
            }
        } else {
            val file = image ?: return false
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeFile(file.path, bounds)
            var sample = 1
            while (bounds.outWidth / sample > 960 || bounds.outHeight / sample > 960) sample *= 2
            val options = BitmapFactory.Options().apply { inSampleSize = sample }
            BitmapFactory.decodeFile(file.path, options)?.let { applyExifOrientation(file, it) }
        } ?: return false
        val framed = centerFill(bitmap, 384)
        return try {
            @Suppress("DEPRECATION")
            val format = if (Build.VERSION.SDK_INT >= 30) Bitmap.CompressFormat.WEBP_LOSSY else Bitmap.CompressFormat.WEBP
            dest.outputStream().use { framed.compress(format, 76, it) }
        } finally {
            if (!framed.isRecycled) framed.recycle()
            if (bitmap != framed && !bitmap.isRecycled) bitmap.recycle()
        }
    }

    private fun centerFill(bitmap: Bitmap, side: Int): Bitmap {
        val size = minOf(bitmap.width, bitmap.height).coerceAtLeast(1)
        val x = ((bitmap.width - size) / 2).coerceAtLeast(0)
        val y = ((bitmap.height - size) / 2).coerceAtLeast(0)
        val square = Bitmap.createBitmap(bitmap, x, y, size, size)
        if (square.width == side && square.height == side) return square
        val scaled = Bitmap.createScaledBitmap(square, side, side, true)
        if (scaled != square && square != bitmap) square.recycle()
        return scaled
    }

    private fun stampExif(jpeg: File, photo: CloudPhoto) {
        try {
            val exif = ExifInterface(jpeg)
            if (photo.latitude != null && photo.longitude != null) {
                exif.setLatLong(photo.latitude, photo.longitude)
            }
            val taken = photo.takenAt ?: photo.createdAt
            val text = SimpleDateFormat("yyyy:MM:dd HH:mm:ss", Locale.US).format(Date(taken))
            exif.setAttribute(ExifInterface.TAG_DATETIME_ORIGINAL, text)
            exif.saveAttributes()
        } catch (_: Exception) {
        }
    }

    private fun insert(
        context: Context,
        source: File,
        displayName: String,
        mime: String,
        video: Boolean,
        takenAt: Long?,
        latitude: Double?,
        longitude: Double?,
        rewriteExif: Boolean = true,
    ): Uri {
        val resolver = context.contentResolver
        val collection = if (video) {
            MediaStore.Video.Media.EXTERNAL_CONTENT_URI
        } else {
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        }
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, displayName)
            put(MediaStore.MediaColumns.MIME_TYPE, mime)
            if (takenAt != null) put(MediaStore.MediaColumns.DATE_TAKEN, takenAt)
            if (Build.VERSION.SDK_INT >= 29) {
                val folder = if (video) Environment.DIRECTORY_MOVIES else Environment.DIRECTORY_PICTURES
                put(MediaStore.MediaColumns.RELATIVE_PATH, "$folder/云册")
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            } else {
                val root = Environment.getExternalStoragePublicDirectory(
                    if (video) Environment.DIRECTORY_MOVIES else Environment.DIRECTORY_PICTURES,
                )
                val dir = File(root, "云册")
                if (!dir.exists() && !dir.mkdirs()) {
                    throw ArchiveException("保存到相册失败：没有写入相册的权限")
                }
                var target = File(dir, displayName)
                if (target.exists()) target = File(dir, "${UUID.randomUUID()}-$displayName")
                put(MediaStore.MediaColumns.DATA, target.absolutePath)
            }
        }
        val uri = try {
            resolver.insert(collection, values)
        } catch (error: Exception) {
            throw ArchiveException("保存到相册失败：${error.message ?: "没有写入相册的权限"}")
        } ?: throw ArchiveException("保存到相册失败：没有写入相册的权限")
        try {
            resolver.openOutputStream(uri)?.use { output ->
                val bytes = source.inputStream().use { it.copyTo(output, 256 * 1024) }
                if (bytes <= 0 || bytes != source.length()) throw ArchiveException("写入相册的文件不完整")
            } ?: throw ArchiveException("保存到相册失败：没有写入相册的权限")
            if (rewriteExif && !video && latitude != null && longitude != null) {
                try {
                    resolver.openFileDescriptor(uri, "rw")?.use { descriptor ->
                        val exif = ExifInterface(descriptor.fileDescriptor)
                        exif.setLatLong(latitude, longitude)
                        exif.saveAttributes()
                    }
                } catch (_: Exception) {
                }
            }
            if (Build.VERSION.SDK_INT >= 29) {
                val done = ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }
                if (resolver.update(uri, done, null, null) != 1) throw ArchiveException("相册未能发布该文件")
            }
            return uri
        } catch (error: ArchiveException) {
            resolver.delete(uri, null, null)
            throw error
        } catch (error: Exception) {
            resolver.delete(uri, null, null)
            throw ArchiveException("保存到相册失败：${error.message ?: "没有写入相册的权限"}")
        }
    }
}

fun decodePreview(file: File, maxSide: Int): Bitmap? {
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeFile(file.path, bounds)
    if (bounds.outWidth <= 0 || bounds.outHeight <= 0) {
        if (Build.VERSION.SDK_INT >= 28) {
            return try {
                val source = ImageDecoderSource(file)
                source.decode(maxSide)
            } catch (_: Exception) {
                null
            }
        }
        return null
    }
    var sample = 1
    while (bounds.outWidth / sample > maxSide || bounds.outHeight / sample > maxSide) sample *= 2
    val options = BitmapFactory.Options().apply { inSampleSize = sample.coerceAtLeast(1) }
    val decoded = BitmapFactory.decodeFile(file.path, options) ?: return null
    return fitLongestSide(applyExifOrientation(file, decoded), maxSide)
}

private fun applyExifOrientation(file: File, bitmap: Bitmap): Bitmap {
    val orientation = try {
        ExifInterface(file).getAttributeInt(ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL)
    } catch (_: Exception) {
        return bitmap
    }
    val matrix = Matrix()
    when (orientation) {
        ExifInterface.ORIENTATION_FLIP_HORIZONTAL -> matrix.setScale(-1f, 1f)
        ExifInterface.ORIENTATION_ROTATE_180 -> matrix.setRotate(180f)
        ExifInterface.ORIENTATION_FLIP_VERTICAL -> matrix.setScale(1f, -1f)
        ExifInterface.ORIENTATION_TRANSPOSE -> {
            matrix.setRotate(90f)
            matrix.postScale(-1f, 1f)
        }
        ExifInterface.ORIENTATION_ROTATE_90 -> matrix.setRotate(90f)
        ExifInterface.ORIENTATION_TRANSVERSE -> {
            matrix.setRotate(270f)
            matrix.postScale(-1f, 1f)
        }
        ExifInterface.ORIENTATION_ROTATE_270 -> matrix.setRotate(270f)
        else -> return bitmap
    }
    val turned = Bitmap.createBitmap(bitmap, 0, 0, bitmap.width, bitmap.height, matrix, true)
    if (turned != bitmap) bitmap.recycle()
    return turned
}

private fun fitLongestSide(bitmap: Bitmap, maxSide: Int): Bitmap {
    val longest = maxOf(bitmap.width, bitmap.height)
    if (longest <= maxSide || longest <= 0) return bitmap
    val scale = maxSide.toFloat() / longest
    val scaled = Bitmap.createScaledBitmap(
        bitmap,
        (bitmap.width * scale).roundToInt().coerceAtLeast(1),
        (bitmap.height * scale).roundToInt().coerceAtLeast(1),
        true,
    )
    if (scaled != bitmap) bitmap.recycle()
    return scaled
}

private class ImageDecoderSource(val file: File) {
    fun decode(maxSide: Int): Bitmap {
        val source = android.graphics.ImageDecoder.createSource(file)
        return android.graphics.ImageDecoder.decodeBitmap(source) { decoder, info, _ ->
            decoder.allocator = android.graphics.ImageDecoder.ALLOCATOR_SOFTWARE
            val width = info.size.width
            val height = info.size.height
            val longest = maxOf(width, height)
            if (longest > maxSide) {
                val scale = maxSide.toDouble() / longest
                decoder.setTargetSize(
                    (width * scale).roundToInt().coerceAtLeast(1),
                    (height * scale).roundToInt().coerceAtLeast(1),
                )
            }
        }
    }
}
