package com.yunce.photo.net

import android.content.Context
import android.net.Uri
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.database.StandaloneDatabaseProvider
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.cache.CacheDataSource
import androidx.media3.datasource.cache.LeastRecentlyUsedCacheEvictor
import androidx.media3.datasource.cache.SimpleCache
import java.io.File
import java.io.IOException
import kotlinx.coroutines.ensureActive
import kotlin.coroutines.coroutineContext

/** 播放按需缓存，保存时只从网络补齐缺失的区间。每个应用进程只创建一个实例。 */
class VideoCache(context: Context) {
    private val cache = SimpleCache(
        File(context.cacheDir, "YunCeVideo"),
        LeastRecentlyUsedCacheEvictor(1024L * 1024 * 1024),
        StandaloneDatabaseProvider(context),
    )
    private val upstream = DefaultDataSource.Factory(context)
    private fun cached() = CacheDataSource.Factory()
        .setCache(cache)
        .setUpstreamDataSourceFactory(upstream)
        .setFlags(CacheDataSource.FLAG_IGNORE_CACHE_ON_ERROR)

    val factory: DataSource.Factory = DefaultDataSource.Factory(context, cached())

    fun item(url: String, id: String): MediaItem = MediaItem.Builder()
        .setUri(url)
        .setCustomCacheKey(if (url.startsWith("file:")) "local-$id" else id)
        .build()

    fun size() = cache.cacheSpace
    fun clear() = cache.keys.forEach { cache.removeResource(it) }
    fun remove(id: String) {
        cache.removeResource(id)
        cache.removeResource("local-$id")
    }

    suspend fun save(url: String, id: String, dest: File, progress: (Double) -> Unit): File {
        if (dest.isFile && dest.length() > 0) {
            progress(1.0)
            return dest
        }
        dest.parentFile?.mkdirs()
        val partial = File.createTempFile("video-", ".part", dest.parentFile)
        val source = cached().setCacheWriteDataSinkFactory(null).createDataSource()
        try {
            val spec = DataSpec.Builder().setUri(Uri.parse(url)).setKey(id).build()
            val length = source.open(spec)
            val buffer = ByteArray(256 * 1024)
            var received = 0L
            var last = 0L
            partial.outputStream().use { out ->
                while (true) {
                    coroutineContext.ensureActive()
                    val n = source.read(buffer, 0, buffer.size)
                    if (n == C.RESULT_END_OF_INPUT) break
                    out.write(buffer, 0, n)
                    received += n
                    val now = android.os.SystemClock.elapsedRealtime()
                    if (length > 0 && now - last >= 100) {
                        last = now
                        progress((received.toDouble() / length).coerceIn(0.0, 1.0))
                    }
                }
            }
            if (received <= 0 || (length >= 0 && received != length)) throw IOException("视频下载不完整")
            if (!partial.renameTo(dest)) throw IOException("无法保存视频缓存")
            progress(1.0)
            return dest
        } finally {
            partial.delete()
            source.close()
        }
    }
}
