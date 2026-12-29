package com.yunce.photo.ui

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class LivePhotoPlaybackTest {
    private val commands = mutableListOf<String>()
    private val playback = LivePhotoPlayback(
        play = { restart -> commands += if (restart) "replay" else "play" },
        pause = { commands += "pause" },
    )

    @Test
    fun autoplayKeepsStillUntilRenderedFrameReachesTexture() {
        playback.start()
        playback.onTextureUpdated()
        assertFalse(playback.showVideo)
        playback.onFirstFrame()
        assertFalse(playback.showVideo)
        playback.onTextureUpdated()
        assertTrue(playback.showVideo)

        playback.onEnded()
        assertFalse(playback.showVideo)
        assertEquals(listOf("play", "pause"), commands)
    }

    @Test
    fun replayWaitsForNewFrameAndReleaseIgnoresLateCallbacks() {
        playback.start()
        playback.onFirstFrame()
        playback.onTextureUpdated()
        playback.onEnded()

        playback.press(atStart = false)
        playback.onTextureUpdated()
        assertFalse(playback.showVideo)
        playback.onFirstFrame()
        playback.release()
        playback.release()
        playback.onTextureUpdated()
        playback.onFirstFrame()
        playback.onTextureUpdated()
        assertFalse(playback.showVideo)
        assertEquals(listOf("play", "pause", "replay", "pause"), commands)
    }

    @Test
    fun holdingDuringAutoplayDoesNotFlashTheStillOrRewindOnRelease() {
        playback.start()
        playback.onFirstFrame()
        playback.onTextureUpdated()
        playback.press(atStart = false)
        assertTrue(playback.showVideo)
        playback.onEnded()
        assertTrue(playback.showVideo)
        playback.release()
        assertFalse(playback.showVideo)
        assertEquals(listOf("play", "replay", "pause"), commands)
    }

    @Test
    fun holdWhileLoadingPlaysOnceAndWaitsForReleaseAtEnd() {
        playback.press(atStart = true)
        assertTrue(commands.isEmpty())
        playback.start()
        playback.onFirstFrame()
        playback.onTextureUpdated()
        playback.onEnded()
        assertTrue(playback.showVideo)
        playback.release()
        assertFalse(playback.showVideo)
        assertEquals(listOf("play", "pause"), commands)
    }

    @Test
    fun pressingAgainAtZeroCanUseFirstFrameRenderedWhilePaused() {
        playback.start()
        playback.press(atStart = true)
        playback.release()
        playback.onFirstFrame()
        playback.onTextureUpdated()
        assertFalse(playback.showVideo)
        playback.press(atStart = true)
        assertTrue(playback.showVideo)
        assertEquals(listOf("play", "pause", "play"), commands)
    }

    @Test
    fun recreatedTextureMustReceiveItsOwnFrame() {
        playback.start()
        playback.onFirstFrame()
        playback.onTextureUpdated()
        playback.onTextureDestroyed()
        playback.onTextureUpdated()
        assertFalse(playback.showVideo)
        playback.onFirstFrame()
        playback.onTextureUpdated()
        assertTrue(playback.showVideo)
    }
}
