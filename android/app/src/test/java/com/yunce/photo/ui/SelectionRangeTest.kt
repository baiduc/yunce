package com.yunce.photo.ui

import androidx.compose.runtime.mutableStateMapOf
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class SelectionRangeTest {
    @Test
    fun changedPermissionsRemoveRevokedItemsAndNeverSelectNewItems() {
        val before = sequenceOf("old", "kept", "excluded")
        val after = sequenceOf("new", "excluded", "kept")
        val normal = refreshedSelection(before, after, setOf("old", "kept"), inverted = false)
        assertEquals(setOf("kept"), normal.keys)
        val exceptions = refreshedSelection(before, after, setOf("excluded"), inverted = true)
        assertEquals(setOf("excluded", "new"), exceptions.keys)
        assertEquals(setOf("kept"), after.toSet() - exceptions.keys)
    }

    @Test
    fun draggingInEitherDirectionRestoresPreexistingSelectionWhenRetracing() {
        val selected = mutableStateMapOf(0 to true, 4 to true, 7 to true)
        val drag = SelectionRange(3, selected) { it }
        assertEquals(setOf(0, 3, 4, 7), selected.keys.toSet())
        drag.extendTo(6)
        assertEquals(setOf(0, 3, 4, 5, 6, 7), selected.keys.toSet())
        drag.extendTo(1)
        assertEquals(setOf(0, 1, 2, 3, 4, 7), selected.keys.toSet())
        drag.extendTo(3)
        assertEquals(setOf(0, 3, 4, 7), selected.keys.toSet())
    }

    @Test
    fun startingOnSelectedItemClearsRangeAndDoesNotToggleHoles() {
        val selected = mutableStateMapOf("a" to true, "c" to true, "d" to true)
        val drag = SelectionRange(2, selected) { "abcd"[it].toString() }
        drag.extendTo(0)
        assertEquals(setOf("d"), selected.keys.toSet())
        drag.extendTo(1)
        drag.extendTo(1)
        assertEquals(setOf("a", "d"), selected.keys.toSet())
    }

    @Test
    fun selectAllUsesTheSameGestureToExcludeAndRestoreRanges() {
        val excluded = mutableStateMapOf<Int, Boolean>()
        SelectionRange(2, excluded) { it }.extendTo(5)
        assertEquals(setOf(2, 3, 4, 5), excluded.keys.toSet())
        SelectionRange(4, excluded) { it }.extendTo(1)
        assertEquals(setOf(5), excluded.keys.toSet())
    }

    @Test
    fun extendingALargeRangeByOneOnlyVisitsItsEnd() {
        val selected = mutableStateMapOf<Int, Boolean>()
        var lookups = 0
        val drag = SelectionRange(0, selected) { lookups++; it }
        drag.extendTo(1_000)
        lookups = 0
        drag.extendTo(1_001)
        assertEquals(1_002, selected.size)
        assertTrue(lookups <= 2)
    }
}
