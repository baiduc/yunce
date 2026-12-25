package com.yunce.photo.ui

import com.yunce.photo.model.CloudPhoto
import com.yunce.photo.model.PhotoKind
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class PreviewLoaderTest {
    private fun photo(id: String) = CloudPhoto(
        id, PhotoKind.Image, 100, 100, null, null, 0L, 100L, "still.jpg", null, "image/jpeg", null,
        hasImage = true, hasVideo = false, hasThumbnail = true, contentId = null, deduped = false,
        latitude = null, longitude = null,
    )

    @Test
    fun neighborsFollowListChangesWithoutWrapping() {
        val a = photo("a")
        val b = photo("b")
        val c = photo("c")
        val items = mutableListOf(a, b)
        assertEquals(null to null, items.neighborsOf(-1))
        assertEquals(null to b, items.neighborsOf(0))
        assertEquals(a to null, items.neighborsOf(1))
        items.add(c)
        assertEquals(a to c, items.neighborsOf(1))
        val inserted = photo("new")
        items.add(1, inserted)
        assertEquals(inserted to c, items.neighborsOf(items.indexOf(b)))
    }

    @Test
    fun openingNeighborKeepsItsDownloadAndDecode() = runBlocking {
        val started = CompletableDeferred<Unit>()
        val result = CompletableDeferred<String>()
        var calls = 0
        val previews = PreviewLoader(this) {
            calls++
            started.complete(Unit)
            result.await()
        }
        val neighbor = photo("right")
        val preload = launch { previews.prefetch(neighbor) {} }
        started.await()
        preload.cancelAndJoin()
        previews.retain("right", "middle", "next")
        val foreground = async { previews.loadStill(neighbor) }
        result.complete("decoded")
        assertEquals("decoded", foreground.await())
        assertEquals("decoded", previews.loadStill(neighbor))
        assertEquals(1, calls)
    }

    @Test
    fun movingPastNeighborsCancelsStaleWorkAndKeepsZoomedImage() = runBlocking {
        val started = CompletableDeferred<Unit>()
        val previews = PreviewLoader(this) {
            if (it.id == "old") {
                started.complete(Unit)
                awaitCancellation()
            }
            it.id
        }
        val old = launch { previews.prefetch(photo("old")) {} }
        started.await()
        previews.loadStill(photo("a"))
        previews.loadStill(photo("b"))
        previews.images["b"] = "zoomed"
        previews.retain("c", "b", "d")
        old.join()
        assertTrue(old.isCancelled)
        assertEquals("zoomed", previews.loadStill(photo("b")))
        assertEquals(setOf("b"), previews.images.keys.toSet())
    }

    @Test
    fun preloadsOnlyAvailableMediaForEachKind() = runBlocking {
        val videos = mutableListOf<String>()
        val previews = PreviewLoader(this) { it.id }
        val items = listOf(
            photo("image"),
            photo("live").copy(kind = PhotoKind.Live, hasVideo = true),
            photo("movie").copy(kind = PhotoKind.Video, hasImage = false, hasVideo = true),
        )
        for (item in items) previews.prefetch(item) { videos.add(item.id) }
        assertEquals(setOf("image", "live"), previews.images.keys.toSet())
        assertEquals(listOf("live", "movie"), videos)
    }

    @Test
    fun failedPreloadAllowsPairedVideoOtherNeighborAndForegroundRetry() = runBlocking {
        var failedOnce = false
        val previews = PreviewLoader(this) {
            if (it.id == "left" && !failedOnce) {
                failedOnce = true
                error("offline")
            }
            it.id
        }
        val right = async { previews.loadStill(photo("right")) }
        val left = photo("left").copy(kind = PhotoKind.Live, hasVideo = true)
        var attemptedVideo = false
        previews.prefetch(left) {
            attemptedVideo = true
            error("video offline")
        }
        assertTrue(attemptedVideo)
        assertEquals("right", right.await())
        assertEquals("left", previews.loadStill(left))
    }
}
