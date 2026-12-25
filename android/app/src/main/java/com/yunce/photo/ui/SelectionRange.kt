package com.yunce.photo.ui

import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.awaitLongPressOrCancellation
import androidx.compose.foundation.gestures.scrollBy
import androidx.compose.foundation.lazy.grid.LazyGridState
import androidx.compose.runtime.snapshots.SnapshotStateMap
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.PointerInputScope
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlin.math.abs

/** 全选时记录未选项。新增或新授权的项目必须由用户自己勾选。 */
internal fun <K> refreshedSelection(
    previous: Sequence<K>,
    current: Sequence<K>,
    recorded: Set<K>,
    inverted: Boolean,
): Map<K, Boolean> {
    val previousKeys = if (inverted) previous.toHashSet() else emptySet()
    return current.filter { it in recorded || (inverted && it !in previousKeys) }.associateWith { true }
}

/** 一次长按拖动。普通模式记录已选项，全选模式记录排除项，两种模式都取反起点的记录。 */
internal class SelectionRange<K>(
    private val anchor: Int,
    private val selection: SnapshotStateMap<K, Boolean>,
    private val keyAt: (Int) -> K,
) {
    private val original = selection.toMap()
    private val add = keyAt(anchor) !in original
    private var end = anchor

    init {
        apply(anchor, add)
    }

    fun extendTo(index: Int) {
        if (index == end) return
        val range = minOf(anchor, index)..maxOf(anchor, index)
        // 仅更新新旧终点之间的格子，回拖时还原长按前的状态。
        for (i in minOf(index, end)..maxOf(index, end)) {
            apply(i, if (i in range) add else keyAt(i) in original)
        }
        end = index
    }

    private fun apply(index: Int, present: Boolean) {
        val key = keyAt(index)
        if (present) selection[key] = true else selection.remove(key)
    }
}

internal suspend fun PointerInputScope.dragSelect(
    grid: LazyGridState,
    begin: (Int) -> SelectionRange<*>,
) = coroutineScope {
    val speed = 800.dp.toPx()
    awaitEachGesture {
        val down = awaitFirstDown(requireUnconsumed = false)
        val anchor = grid.indexAt(down.position, exact = true) ?: return@awaitEachGesture
        val press = awaitLongPressOrCancellation(down.id) ?: return@awaitEachGesture
        val range = begin(anchor)
        var finger: Offset? = null
        val height = size.height
        val edge = minOf(56.dp.toPx(), height / 3f).coerceAtLeast(1f)
        val scroll = launch {
            var frame = withFrameNanos { it }
            while (isActive) {
                val now = withFrameNanos { it }
                val seconds = ((now - frame) / 1_000_000_000f).coerceAtMost(0.05f)
                frame = now
                val point = finger ?: continue
                val direction = when {
                    point.y < edge -> (point.y - edge) / edge
                    point.y > height - edge -> (point.y - height + edge) / edge
                    else -> continue
                }
                if (grid.scrollBy(direction.coerceIn(-1f, 1f) * speed * seconds) != 0f) {
                    grid.indexAt(point)?.let(range::extendTo)
                }
            }
        }
        try {
            while (true) {
                // 长按后在子项之前消费抬手事件，避免点击又把起点切换一次。
                val event = awaitPointerEvent(PointerEventPass.Initial)
                val change = event.changes.firstOrNull { it.id == press.id } ?: break
                change.consume()
                if (!change.pressed) break
                if (finger == null && (change.position - press.position).getDistance() < viewConfiguration.touchSlop) {
                    continue
                }
                finger = change.position
                grid.indexAt(change.position)?.let(range::extendTo)
            }
        } finally {
            scroll.cancel()
        }
    }
}

private fun LazyGridState.indexAt(point: Offset, exact: Boolean = false): Int? {
    val visible = layoutInfo.visibleItemsInfo
    // 拖到间隙或末行的空位时，取同一行最近的格子。
    val row = visible.minByOrNull { abs(it.offset.y + it.size.height / 2f - point.y) } ?: return null
    val item = visible.asSequence().filter { it.offset.y == row.offset.y }
        .minByOrNull { abs(it.offset.x + it.size.width / 2f - point.x) } ?: return null
    if (exact && (point.x < item.offset.x || point.x >= item.offset.x + item.size.width ||
            point.y < item.offset.y || point.y >= item.offset.y + item.size.height)) return null
    return item.index
}
