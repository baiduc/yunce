package com.yunce.photo.model

import org.junit.Assert.assertEquals
import org.junit.Test

class UploadParallelismTest {
    private val slots = UploadParallelism()

    @Test
    fun newInstallStartsAtFiveAndExistingPreferencesSurvive() {
        assertEquals(5, UploadParallelism.restored(null))
        assertEquals(5, UploadParallelism.restored(0))
        for (n in 1..10) assertEquals(n, UploadParallelism.restored(n))
        assertEquals(1, UploadParallelism.restored(-1))
        assertEquals(10, UploadParallelism.restored(11))
    }

    @Test
    fun tenTransfersRemainAvailableAcrossConfirmationsAndRecovery() {
        assertEquals(10, slots.limit(10))
        repeat(30) {
            slots.noteCompletion()
            assertEquals(10, slots.sample(10, active = 10, moving = 10, stalled = 0))
        }
        repeat(6) { slots.sample(10, active = 10, moving = 9, stalled = 1) }
        assertEquals(9, slots.limit(10))
        repeat(12) { slots.sample(10, active = 9, moving = 9, stalled = 0) }
        assertEquals(10, slots.limit(10))
        slots.reset()
        assertEquals(10, slots.limit(10))
    }

    @Test
    fun sporadicStallsDoNotChangeParallelism() {
        repeat(60) { tick ->
            val stalled = if (tick % 3 == 0) 1 else 0
            assertEquals(4, slots.sample(4, active = 4, moving = 4 - stalled, stalled = stalled))
        }
    }

    @Test
    fun repeatedStallsDrainNaturallyAndNeverDropBelowTwo() {
        repeat(5) { assertEquals(4, slots.sample(4, 4, 3, 1)) }
        assertEquals(3, slots.sample(4, 4, 3, 1))
        // 降到三路后，旧的四路尚未传完，不能继续降档。
        repeat(12) { assertEquals(3, slots.sample(4, 4, 3, 1)) }
        repeat(5) { assertEquals(3, slots.sample(4, 3, 1, 2)) }
        assertEquals(2, slots.sample(4, 3, 1, 2))
        repeat(24) { assertEquals(2, slots.sample(4, 2, 1, 1)) }
    }

    @Test
    fun stableTrafficAddsOneAtATimeAndRespectsSettings() {
        repeat(6) { slots.sample(4, 4, 3, 1) }
        repeat(6) { slots.sample(4, 3, 2, 1) }
        repeat(11) { assertEquals(2, slots.sample(4, 2, 2, 0)) }
        assertEquals(3, slots.sample(4, 2, 2, 0))
        repeat(11) { assertEquals(3, slots.sample(4, 3, 3, 0)) }
        assertEquals(4, slots.sample(4, 3, 3, 0))
        for (limit in 1..3) {
            repeat(18) { assertEquals(limit, slots.sample(limit, limit, limit, 0)) }
        }
    }

    @Test
    fun networkOutageAndPreparationDoNotCountAsRecovery() {
        repeat(6) { slots.sample(4, 4, 3, 1) }
        repeat(30) {
            assertEquals(3, slots.sample(4, 3, 0, 3))
            assertEquals(3, slots.sample(4, 3, 0, 0))
        }
        // 短任务在两个采样点之间传完，也可逐步恢复。
        repeat(12) {
            slots.noteCompletion()
            slots.sample(4, 3, 0, 0)
        }
        assertEquals(4, slots.limit(4))
    }

    @Test
    fun pauseOrNewQueueStartsWithUserLimit() {
        repeat(6) { slots.sample(3, 3, 1, 2) }
        assertEquals(2, slots.limit(3))
        slots.reset()
        assertEquals(3, slots.limit(3))
        assertEquals(4, slots.limit(4))
        repeat(24) {
            assertEquals(1, slots.sample(1, 1, 0, 1))
            assertEquals(2, slots.sample(2, 2, 1, 1))
        }
    }
}
