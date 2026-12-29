package com.yunce.photo.ui

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue

/** 每张实况图独立管理自动播放、长按重播和静图遮盖。 */
internal class LivePhotoPlayback(
    private val play: (restart: Boolean) -> Unit,
    private val pause: () -> Unit,
) {
    private enum class Frame { Empty, Rendered, Displayed }

    private var frame by mutableStateOf(Frame.Empty)
    private var playing by mutableStateOf(false)
    private var started = false
    private var holding = false
    val hasFrame: Boolean get() = frame == Frame.Displayed
    val showVideo: Boolean get() = playing && hasFrame

    fun start() {
        started = true
        frame = Frame.Empty
        playing = true
        play(false)
    }

    fun press(atStart: Boolean) {
        holding = true
        if (!started || (playing && atStart)) return
        // 已在零点时播放器可能不会再回调首帧。自动播放中重播也保留正在显示的画面。
        if (!atStart && !showVideo) frame = Frame.Empty
        playing = true
        play(!atStart)
    }

    fun release() {
        holding = false
        stop()
    }

    fun onFirstFrame() {
        if (frame == Frame.Empty) frame = Frame.Rendered
    }

    fun onTextureUpdated() {
        if (frame == Frame.Rendered) frame = Frame.Displayed
    }

    fun onTextureDestroyed() {
        frame = Frame.Empty
    }

    fun onEnded() {
        if (!holding) stop()
    }

    fun stop() {
        if (!playing) return
        playing = false
        // 保留末帧供静图淡入，下次长按时再回到开头。
        pause()
    }
}
