package com.yunce.photo.model

import com.yunce.photo.model.LibraryRequests.Load
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class LibraryRequestsTest {
    private val page = PhotoPage(emptyList(), 0, 0, null)

    @Test
    fun fastRefreshAndFailedRefreshBothFinish() = runBlocking {
        val requests = LibraryRequests()
        assertEquals(page, requests.load(Load.Refresh) {
            assertEquals(Load.Refresh, requests.loading)
            page
        })
        assertNull(requests.loading)
        val failure = runCatching { requests.load(Load.Refresh) { throw ApiException.Decoding() } }
        assertTrue(failure.exceptionOrNull() is ApiException.Decoding)
        assertNull(requests.loading)
    }

    @Test
    fun refreshReplacesPaginationAndIgnoresRepeatedPulls() = runBlocking {
        val requests = LibraryRequests()
        val more = async(start = CoroutineStart.UNDISPATCHED) {
            requests.load(Load.More) { awaitCancellation() }
        }
        val result = CompletableDeferred<PhotoPage>()
        val refresh = async(start = CoroutineStart.UNDISPATCHED) {
            requests.load(Load.Refresh) { result.await() }
        }
        more.join()
        assertTrue(more.isCancelled)
        assertEquals(Load.Refresh, requests.loading)
        assertNull(requests.load(Load.Refresh) { error("不能重复刷新") })
        assertNull(requests.load(Load.More) { error("刷新中不能加载旧分页") })
        result.complete(page)
        assertEquals(page, refresh.await())
        assertNull(requests.loading)
    }

    @Test
    fun switchingFilterOrLeavingPageCancelsTheOldRequest() = runBlocking {
        val requests = LibraryRequests()
        val refresh = async(start = CoroutineStart.UNDISPATCHED) {
            requests.load(Load.Refresh) { awaitCancellation() }
        }
        val nextFilter = async(start = CoroutineStart.UNDISPATCHED) {
            requests.load(Load.Initial) { awaitCancellation() }
        }
        refresh.join()
        assertTrue(refresh.isCancelled)
        assertEquals(Load.Initial, requests.loading)
        requests.cancel()
        nextFilter.join()
        assertTrue(nextFilter.isCancelled)
        assertNull(requests.loading)

        val leaving = async(start = CoroutineStart.UNDISPATCHED) {
            requests.load(Load.Refresh) { awaitCancellation() }
        }
        leaving.cancelAndJoin()
        assertNull(requests.loading)
    }

    @Test
    fun timeoutReleasesRefreshAndAllowsRetry() = runBlocking {
        val requests = LibraryRequests(timeoutMillis = 100)
        val failure = runCatching { requests.load(Load.Refresh) { awaitCancellation() } }
        assertTrue(failure.exceptionOrNull() is ApiException.Transport)
        assertNull(requests.loading)
        assertEquals(page, requests.load(Load.Refresh) { page })
    }
}
