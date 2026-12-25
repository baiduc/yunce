package com.yunce.photo.ui

import androidx.compose.runtime.mutableStateMapOf
import com.yunce.photo.model.CloudPhoto
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.async
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.job

/** 滑动手势和预加载按相同顺序取相邻项。刷新后找不到当前项时不回绕到列表开头。 */
internal fun List<CloudPhoto>.neighborsOf(index: Int): Pair<CloudPhoto?, CloudPhoto?> =
    if (index in indices) getOrNull(index - 1) to getOrNull(index + 1) else null to null

/** 在详情页主协程中管理原图。任务跟随资源，邻页变为当前页时可以继续同一次下载和解码。 */
internal class PreviewLoader<T : Any>(
    private val scope: CoroutineScope,
    private val decode: suspend (CloudPhoto) -> T?,
) {
    val images = mutableStateMapOf<String, T>()
    private val pending = mutableMapOf<String, Deferred<Result<T?>>>()

    fun retain(current: String, previous: String?, next: String?) {
        val keep = setOf(current, previous, next)
        images.keys.removeAll { it !in keep }
        for (id in pending.keys - keep) pending.remove(id)?.cancel()
    }

    suspend fun prefetch(photo: CloudPhoto, video: suspend () -> Unit) {
        if (photo.hasImage) silently { loadStill(photo) }
        if (photo.hasVideo) silently(video)
    }

    private suspend fun silently(action: suspend () -> Unit) {
        try {
            action()
        } catch (error: CancellationException) {
            throw error
        } catch (_: Exception) {
            // 实况静图和视频可以独立预读，翻到该页时仍可重试。
        }
    }

    suspend fun loadStill(photo: CloudPhoto): T? {
        val id = photo.id
        images[id]?.let { return it }
        val task = pending.getOrPut(id) {
            scope.async(start = CoroutineStart.LAZY) {
                try {
                    val image = decode(photo)
                    ensureActive()
                    if (image != null) images[id] = image
                    Result.success(image)
                } catch (error: CancellationException) {
                    throw error
                } catch (error: Exception) {
                    // 由等待任务的页面决定是否显示错误，预读失败不取消同一作用域的其他任务。
                    Result.failure(error)
                } finally {
                    if (pending[id] === coroutineContext.job) pending.remove(id)
                }
            }
        }
        return task.await().getOrThrow()
    }
}
