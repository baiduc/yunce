package com.yunce.photo.model

import com.yunce.photo.model.LibraryAction.Delete
import com.yunce.photo.model.LibraryAction.Download
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class LibrarySelectionTest {
    private val selection = LibrarySelection()
    private val photos = listOf(PhotoKind.Image, PhotoKind.Live, PhotoKind.Video).map { kind ->
        CloudPhoto(
            kind.wire, kind, 100, 100, null, null, 0L, 100L, null, null, null, null,
            hasImage = kind != PhotoKind.Video, hasVideo = kind != PhotoKind.Image,
            hasThumbnail = true, contentId = null, deduped = false, latitude = null, longitude = null,
        )
    }

    @Test
    fun deselectingLastItemAndCancellingBothLeaveSelectionMode() {
        assertFalse(selection.prepare(Delete, photos))
        selection.toggle("image")
        assertTrue(selection.active)
        selection.toggle("image")
        assertFalse(selection.active)
        selection.toggleAll(photos)
        assertEquals(3, selection.count)
        selection.toggleAll(photos)
        assertFalse(selection.active)
        selection.toggle("video")
        selection.clear()
        assertFalse(selection.active)
    }

    @Test
    fun cancellingDeleteOrDenyingPermissionLeavesSelectionIntact() = runBlocking {
        selection.toggleAll(photos)
        for (action in LibraryAction.entries) {
            assertTrue(selection.prepare(action, photos))
            selection.dismissRequest()
            assertNull(selection.run(action) { _, _ -> error("取消后不能处理任何项目") })
            assertEquals(photos.size, selection.count)
            assertFalse(selection.locked)
        }
    }

    @Test
    fun confirmedDeleteOnlyIncludesTheOriginalIdsEvenWhenGridChanges() = runBlocking {
        val grid = photos.take(2).toMutableList()
        selection.toggleAll(grid)
        grid += photos.last()
        assertFalse("video" in selection)
        assertTrue(selection.prepare(Delete, grid))
        grid.add(0, photos.first().copy(id = "new"))
        selection.toggle("new")
        selection.toggleAll(grid)
        assertNull(selection.run(Download) { _, _ -> error("不能确认其他操作") })
        val result = selection.run(Delete) { photo, _ ->
            assertFalse(selection.prepare(Delete, grid))
            selection.clear()
            grid.remove(photo)
        }
        assertEquals(2, result!!.succeeded)
        assertEquals(listOf("new", "video"), grid.map { it.id })
        assertFalse(selection.active)
        assertNull(selection.run(Delete) { _, _ -> error("同一批不能重复删除") })
    }

    @Test
    fun failedDownloadsStaySelectedAndLivePhotoCountsOnce() = runBlocking {
        selection.toggleAll(photos)
        selection.prepare(Download, photos)
        var delayed: ((Double) -> Unit)? = null
        val result = selection.run(Download) { photo, progress ->
            delayed?.invoke(1.0)
            assertEquals(0f, selection.fraction)
            progress(0.5)
            assertEquals(0.5f, selection.fraction)
            delayed = progress
            if (photo.kind == PhotoKind.Image) error("连接失败")
        }
        assertEquals(BatchResult(Download, 2, 1, 0, "连接失败"), result)
        assertEquals(1, selection.count)
        assertTrue("image" in selection)
        selection.dismissResult()
        selection.prepare(Download, photos)
        assertEquals(listOf("image"), selection.pending!!.photos.map { it.id })
        selection.run(Download) { _, _ -> }
        assertFalse(selection.active)
    }

    @Test
    fun failedMotionPhotoIsNotCountedAsSavedAndCanBeRetried() = runBlocking {
        selection.toggleAll(photos)
        selection.prepare(Download, photos)
        val result = selection.run(Download) { photo, _ ->
            if (photo.kind == PhotoKind.Live) error("实况视频转换失败")
        }
        assertEquals(BatchResult(Download, 2, 1, 0, "实况视频转换失败"), result)
        assertTrue(selection.prepare(Download, photos))
        assertEquals(listOf("live"), selection.pending!!.photos.map { it.id })
    }

    @Test
    fun stoppingFinishesCurrentItemAndKeepsTheRestSelected() = runBlocking {
        selection.toggleAll(photos)
        selection.prepare(Delete, photos)
        val result = selection.run(Delete) { _, _ ->
            selection.stopAfterCurrent()
        }
        assertEquals(BatchResult(Delete, 1, 0, 2, null), result)
        assertFalse("image" in selection)
        assertTrue("live" in selection && "video" in selection)
    }

    @Test
    fun coroutineCancellationReleasesLockAndDoesNotReportSuccess() = runBlocking {
        selection.toggle("image")
        selection.prepare(Download, photos)
        val error = runCatching {
            selection.run(Download) { _, _ -> throw CancellationException() }
        }.exceptionOrNull()
        assertTrue(error is CancellationException)
        assertFalse(selection.locked)
        assertNull(selection.result)
        assertTrue("image" in selection)
    }
}
