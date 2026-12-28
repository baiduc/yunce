package com.yunce.photo.model

/** 每秒随速率更新一次。只控制何时补充新任务，不暂停已经在传的文件。 */
internal class UploadParallelism {
    companion object {
        const val DEFAULT = 5
        const val MAXIMUM = 10

        fun restored(saved: Int?): Int =
            if (saved == null || saved == 0) DEFAULT else saved.coerceIn(1, MAXIMUM)
    }

    private var ceiling = MAXIMUM
    private var seconds = 0
    private var uneven = 0
    private var stableWindows = 0
    private var finished = false

    fun limit(maximum: Int) = maximum.coerceIn(1, ceiling)

    fun reset() {
        ceiling = MAXIMUM
        seconds = 0
        uneven = 0
        stableWindows = 0
        finished = false
    }

    // 小文件可能在两次采样之间就传完，下一秒仍应计作有进展。
    fun noteCompletion() { finished = true }

    fun sample(maximum: Int, active: Int, moving: Int, stalled: Int): Int {
        val current = limit(maximum)
        val progressed = moving > 0 || finished
        finished = false
        // 刚降档时先等多出的任务自然完成。全线停顿交给原有断点重连处理。
        if (maximum <= 2 || active != current || !progressed) return current
        if (stalled > 0) uneven++
        if (++seconds < 6) return current

        // 6 秒内多次出现有的连接前进、有的停住，少补一路。连续两轮平稳再加回一路。
        stableWindows = if (uneven <= 1 && current < minOf(maximum, MAXIMUM)) stableWindows + 1 else 0
        if (uneven >= 3 && current > 2) ceiling = current - 1
        if (stableWindows == 2) {
            ceiling = current + 1
            stableWindows = 0
        }
        seconds = 0
        uneven = 0
        return limit(maximum)
    }
}
