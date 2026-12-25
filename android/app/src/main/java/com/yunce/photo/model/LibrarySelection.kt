package com.yunce.photo.model

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.yunce.photo.media.PhotoArchive
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.ensureActive
import kotlin.coroutines.coroutineContext

internal enum class LibraryAction(val title: String) { Download("下载"), Delete("删除") }

internal class LibraryBatch(val action: LibraryAction, val photos: List<CloudPhoto>)

internal data class BatchResult(
    val action: LibraryAction,
    val succeeded: Int,
    val failed: Int,
    val skipped: Int,
    val separate: Int,
    val error: String?,
)

/** 选择以云端 ID 为准。请求权限或确认删除之前固定这一次操作的范围。 */
internal class LibrarySelection {
    private val ids = mutableStateMapOf<String, Unit>()
    val count get() = ids.size
    val active get() = count > 0 || locked
    val locked get() = pending != null || running != null
    var pending by mutableStateOf<LibraryBatch?>(null)
        private set
    var running by mutableStateOf<LibraryBatch?>(null)
        private set
    var completed by mutableIntStateOf(0)
        private set
    var fraction by mutableFloatStateOf(0f)
        private set
    var stopping by mutableStateOf(false)
        private set
    var result by mutableStateOf<BatchResult?>(null)
        private set

    operator fun contains(id: String) = id in ids

    fun toggle(id: String) {
        if (locked) return
        if (ids.remove(id) == null) ids[id] = Unit
    }

    fun toggleAll(photos: List<CloudPhoto>) {
        if (locked) return
        if (count == photos.size) ids.clear() else ids.putAll(photos.associate { it.id to Unit })
    }

    fun clear() {
        if (!locked) ids.clear()
    }

    fun prepare(action: LibraryAction, photos: List<CloudPhoto>): Boolean {
        if (locked || count == 0) return false
        val selected = photos.filter { it.id in ids }
        if (selected.isEmpty()) return false
        pending = LibraryBatch(action, selected)
        return true
    }

    fun dismissRequest() { pending = null }
    fun dismissResult() { result = null }
    fun stopAfterCurrent() { stopping = true }

    suspend fun run(
        action: LibraryAction,
        process: suspend (CloudPhoto, (Double) -> Unit) -> PhotoArchive.Saved?,
    ): BatchResult? {
        val batch = pending?.takeIf { it.action == action } ?: return null
        running = batch
        pending = null
        completed = 0
        fraction = 0f
        stopping = false
        var failed = 0
        var separate = 0
        var error: String? = null
        try {
            for ((index, photo) in batch.photos.withIndex()) {
                coroutineContext.ensureActive()
                if (stopping) break
                try {
                    val saved = process(photo) { value ->
                        if (running === batch && index == completed) fraction = value.toFloat().coerceIn(0f, 1f)
                    }
                    if (saved == PhotoArchive.Saved.Separate) separate++
                    ids.remove(photo.id)
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (failure: Exception) {
                    failed++
                    if (error == null) error = failure.message
                }
                completed++
                fraction = 0f
            }
            return BatchResult(action, completed - failed, failed, batch.photos.size - completed, separate, error)
                .also { result = it }
        } finally {
            running = null
        }
    }
}
