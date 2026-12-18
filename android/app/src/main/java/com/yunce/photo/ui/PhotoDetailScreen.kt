package com.yunce.photo.ui

import android.Manifest
import android.content.Intent
import android.location.Geocoder
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Build
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.FastOutSlowInEasing
import androidx.compose.animation.core.animate
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import android.graphics.Matrix
import android.graphics.RectF
import android.view.TextureView
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.requiredWidth
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.Info
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.pointerInteropFilter
import androidx.compose.ui.input.pointer.util.VelocityTracker
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.media3.common.C
import androidx.media3.common.Player
import androidx.media3.common.VideoSize
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.ui.AspectRatioFrameLayout
import androidx.media3.ui.PlayerView
import com.yunce.photo.media.PhotoArchive
import com.yunce.photo.media.Access
import com.yunce.photo.media.decodePreview
import com.yunce.photo.model.AppModel
import com.yunce.photo.model.CloudPhoto
import com.yunce.photo.model.MediaRole
import com.yunce.photo.model.PhotoKind
import com.yunce.photo.model.YunCeFormat
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.util.Locale
import java.io.File
import kotlin.coroutines.cancellation.CancellationException
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

private fun liveBufferedEnough(player: Player): Boolean {
    val duration = player.duration
    if (duration == C.TIME_UNSET || duration <= 0L) return false
    val need = min(duration, 3_000L)
    return player.bufferedPosition + 200 >= need
}

private fun liveBufferFraction(player: Player): Float? {
    if (liveBufferedEnough(player)) return null
    val duration = player.duration
    if (duration == C.TIME_UNSET || duration <= 0L) return 0f
    val need = min(duration, 3_000L).toFloat()
    return (player.bufferedPosition.toFloat() / need).coerceIn(0f, 0.99f)
}

private fun previewCaption(
    kind: PhotoKind,
    originalShown: Boolean,
    thumbShown: Boolean,
    imageProgress: Float?,
    liveBuffer: Float?,
): String? {
    if (kind != PhotoKind.Image && kind != PhotoKind.Live) return null
    val buffer = liveBuffer
    val liveLoading = kind == PhotoKind.Live && buffer != null
    val parts = mutableListOf<String>()
    if (originalShown) parts += "原图" else if (thumbShown) parts += "缩略图"
    if (!originalShown && imageProgress != null) {
        parts += "原图 ${(imageProgress * 100).toInt().coerceIn(0, 100)}%"
    }
    if (buffer != null && kind == PhotoKind.Live) {
        parts += "实况 ${(buffer * 100).toInt().coerceIn(0, 99)}%"
    }
    val stillSettled = originalShown || (thumbShown && imageProgress == null)
    if (kind == PhotoKind.Live && !liveLoading && stillSettled) {
        val source = if (originalShown) "原图 · " else "缩略图 · "
        return source + "按住画面播放。保存到相册后，仍是实况图。"
    }
    if (parts.isEmpty()) return null
    return parts.joinToString(" · ")
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalComposeUiApi::class)
@Composable
fun PhotoDetailScreen(model: AppModel, initial: CloudPhoto, onDismiss: () -> Unit) {
    val colors = palette()
    val context = LocalContext.current
    val haptic = LocalHapticFeedback.current
    val scope = rememberCoroutineScope()
    val density = LocalDensity.current
    var currentId by remember { mutableStateOf(initial.id) }
    var loadKey by remember { mutableStateOf(0) }
    val item = model.photos.getOrNull(model.photoIndex(currentId)) ?: initial
    var stillFor by remember { mutableStateOf<String?>(null) }
    var remoteVideo by remember { mutableStateOf<String?>(null) }
    var videoFor by remember { mutableStateOf<String?>(null) }
    var liveVideo by remember { mutableStateOf<String?>(null) }
    var liveFor by remember { mutableStateOf<String?>(null) }
    var liveSurface by remember { mutableStateOf(false) }
    var introDone by remember { mutableStateOf(false) }
    var playToken by remember { mutableIntStateOf(0) }
    var holdSerial by remember { mutableIntStateOf(0) }
    var progress by remember { mutableFloatStateOf(0f) }
    var imageProgress by remember { mutableStateOf<Float?>(null) }
    var imageProgressFor by remember { mutableStateOf<String?>(null) }
    var liveBuffer by remember { mutableStateOf<Float?>(null) }
    var liveRotation by remember { mutableIntStateOf(0) }
    val frameTarget = remember { LiveFrameTarget() }
    var status by remember { mutableStateOf("") }
    var failure by remember { mutableStateOf<String?>(null) }
    var notice by remember { mutableStateOf<String?>(null) }
    var saving by remember { mutableStateOf(false) }
    var showInfo by remember { mutableStateOf(false) }
    var confirmDelete by remember { mutableStateOf(false) }
    var chrome by remember { mutableStateOf(true) }
    var zoom by remember { mutableFloatStateOf(1f) }
    var pan by remember { mutableStateOf(Offset.Zero) }
    var slide by remember { mutableFloatStateOf(0f) }
    var pull by remember { mutableFloatStateOf(0f) }
    val stills = remember { androidx.compose.runtime.mutableStateMapOf<String, ImageBitmap>() }
    val stillOrder = remember { ArrayDeque<String>() }
    val turn = remember { PagerTurn() }
    val flickPx = with(density) { 900.dp.toPx() }
    var holding by remember { mutableStateOf(false) }
    var playing by remember { mutableStateOf(false) }
    var buffering by remember { mutableStateOf(false) }
    var started by remember { mutableStateOf(false) }
    var position by remember { mutableFloatStateOf(0f) }
    var duration by remember { mutableFloatStateOf(0f) }
    var scrubbing by remember { mutableStateOf(false) }
    var scrub by remember { mutableFloatStateOf(0f) }
    var resumeAfterScrub by remember { mutableStateOf(false) }
    val player = remember {
        val control = DefaultLoadControl.Builder()
            .setBufferDurationsMs(500, 30_000, 200, 400)
            .setBackBuffer(30_000, true)
            .build()
        ExoPlayer.Builder(context)
            .setMediaSourceFactory(androidx.media3.exoplayer.source.DefaultMediaSourceFactory(model.videos.factory))
            .setLoadControl(control).build()
    }
    var videoTick by remember { mutableIntStateOf(0) }
    var livePlayback by remember { mutableStateOf(false) }
    DisposableEffect(player) {
        val listener = object : Player.Listener {
            override fun onVideoSizeChanged(videoSize: VideoSize) {
                videoTick += 1
            }

            override fun onRenderedFirstFrame() {
                videoTick += 1
            }
        }
        player.addListener(listener)
        onDispose {
            player.removeListener(listener)
            player.release()
        }
    }
    BackHandler(onBack = onDismiss)

    fun rememberStill(id: String, image: ImageBitmap) {
        stills[id] = image
        stillFor = id
        stillOrder.remove(id)
        stillOrder.addLast(id)
        while (stillOrder.size > 3) {
            val dropped = stillOrder.removeFirst()
            if (dropped != id) stills.remove(dropped)
        }
    }

    suspend fun showStill(subject: CloudPhoto) {
        imageProgressFor = subject.id
        val decoded = stills[subject.id] ?: run {
            imageProgress = 0f
            val file = model.file(subject, MediaRole.Image) { value ->
                if (imageProgressFor == subject.id) imageProgress = value.toFloat()
            }
            withContext(Dispatchers.IO) { decodePreview(file, 2048)?.asImageBitmap() }
        }
        if (currentId != subject.id) return
        if (decoded != null) rememberStill(subject.id, decoded)
        imageProgress = null
    }

    val liveUrl = if (item.kind == PhotoKind.Live && liveFor == item.id) liveVideo else null
    val videoUrl = if (item.kind == PhotoKind.Video && videoFor == item.id) remoteVideo else null

    LaunchedEffect(currentId, loadKey) {
        failure = null
        notice = null
        status = ""
        imageProgress = null
        liveBuffer = null
        liveRotation = 0
        holding = false
        liveSurface = false
        livePlayback = false
        introDone = false
        playing = false
        started = false
        player.stop()
        player.clearMediaItems()
        frameTarget.orientKey = Int.MIN_VALUE
        val subject = item
        val index = model.photoIndex(subject.id)
        launch { model.loadThumb(subject.id) }
        model.photos.getOrNull(index - 1)?.let { launch { model.loadThumb(it.id) } }
        model.photos.getOrNull(index + 1)?.let { launch { model.loadThumb(it.id) } }
        try {
            when (subject.kind) {
                PhotoKind.Image -> {
                    remoteVideo = null
                    videoFor = null
                    liveVideo = null
                    liveFor = null
                    playToken += 1
                    showStill(subject)
                }
                PhotoKind.Video -> {
                    liveVideo = null
                    liveFor = null
                    val url = model.videoPlaybackUrl(subject)
                    if (url == null) {
                        remoteVideo = null
                        videoFor = null
                        playToken += 1
                        failure = "还没有连上电脑"
                        return@LaunchedEffect
                    }
                    remoteVideo = url
                    videoFor = subject.id
                    playToken += 1
                }
                PhotoKind.Live -> {
                    remoteVideo = null
                    videoFor = null
                    if (model.remoteUrl(subject, MediaRole.Video) == null) {
                        liveVideo = null
                        liveFor = null
                        failure = "还没有连上电脑"
                        return@LaunchedEffect
                    }
                    liveVideo = null
                    liveFor = subject.id
                    liveBuffer = null
                    showStill(subject)
                    if (currentId != subject.id) return@LaunchedEffect
                    val url = model.videoPlaybackUrl(subject)
                    if (url == null) {
                        liveVideo = null
                        liveFor = null
                        failure = "还没有连上电脑"
                        return@LaunchedEffect
                    }
                    liveRotation = withContext(Dispatchers.IO) {
                        if (!url.startsWith("file:")) {
                            0
                        } else {
                            val local = runCatching { File(java.net.URI(url)) }.getOrNull()
                            if (local != null && local.isFile) readVideoRotation(local) else 0
                        }
                    }
                    if (currentId != subject.id) return@LaunchedEffect
                    liveVideo = url
                    playToken += 1
                }
            }
            status = ""
        } catch (_: CancellationException) {
        } catch (error: Exception) {
            failure = error.message
            status = ""
        }
    }

    LaunchedEffect(currentId, zoom > 1.5f, stillFor) {
        if (zoom <= 1.5f || stillFor != currentId || !item.hasImage) return@LaunchedEffect
        val image = stills[currentId] ?: return@LaunchedEffect
        val limit = if (Runtime.getRuntime().maxMemory() >= 384L * 1024 * 1024) 4096 else 2560
        if (max(image.width, image.height) >= min(limit, max(item.width, item.height))) return@LaunchedEffect
        delay(180)
        try {
            val file = model.file(item, MediaRole.Image) {}
            val larger = withContext(Dispatchers.IO) { decodePreview(file, limit)?.asImageBitmap() }
            if (larger != null && larger.width > image.width && item.id == currentId) {
                rememberStill(currentId, larger)
            }
        } catch (error: CancellationException) {
            throw error
        } catch (_: Exception) {
            // 已显示的预览仍可使用。
        }
    }

    LaunchedEffect(playToken) {
        if (playToken == 0) return@LaunchedEffect
        val video = if (videoFor == currentId) remoteVideo else null
        val live = if (liveFor == currentId) liveVideo else null
        if (video != null) {
            livePlayback = false
            player.setMediaItem(model.videos.item(video, currentId))
            player.prepare()
            player.playWhenReady = true
            return@LaunchedEffect
        }
        val url = live ?: return@LaunchedEffect
        introDone = false
        liveSurface = false
        livePlayback = true
        player.setMediaItem(model.videos.item(url, currentId))
        player.prepare()
        player.playWhenReady = false
        while (player.mediaItemCount > 0 && livePlayback) {
            val state = player.playbackState
            if (state == Player.STATE_ENDED && !holding) {
                introDone = true
                if (liveSurface) {
                    liveSurface = false
                    player.pause()
                    player.seekTo(0)
                }
            } else if (holding && !player.isPlaying && state != Player.STATE_ENDED && state != Player.STATE_IDLE) {
                liveSurface = true
                player.play()
            } else if (!holding && !introDone && state == Player.STATE_READY && !player.isPlaying) {
                introDone = true
                liveSurface = true
                player.play()
            }
            delay(80)
        }
    }

    LaunchedEffect(player, remoteVideo, videoFor, currentId, chrome) {
        val trackingVideo = videoFor == currentId && remoteVideo != null
        while (trackingVideo) {
            val length = player.duration
            if (!scrubbing && length > 0) {
                val nextDuration = length.toFloat()
                val nextPosition = player.currentPosition.toFloat()
                val nextPlaying = player.isPlaying
                val nextBuffering = player.playbackState == Player.STATE_BUFFERING && player.playWhenReady
                if (duration != nextDuration) duration = nextDuration
                if (!chrome || kotlin.math.abs(position - nextPosition) >= 250f || nextPlaying != playing) {
                    position = nextPosition
                }
                if (playing != nextPlaying) playing = nextPlaying
                if (buffering != nextBuffering) buffering = nextBuffering
                if (nextPlaying && !started) started = true
            } else {
                val nextBuffering = player.playbackState == Player.STATE_BUFFERING && player.playWhenReady
                if (buffering != nextBuffering) buffering = nextBuffering
                if (player.isPlaying && !started) started = true
            }
            delay(if (chrome) 200 else 500)
        }
    }

    fun hold(active: Boolean) {
        holding = active
        if (!livePlayback) return
        if (active) {
            holdSerial += 1
            introDone = true
            liveSurface = true
            player.seekTo(0)
            player.play()
        } else {
            player.pause()
            player.seekTo(0)
            liveSurface = false
        }
    }

    fun neighbor(direction: Int): CloudPhoto? {
        val index = model.photoIndex(currentId)
        if (index < 0) return null
        val next = index + direction
        return model.photos.getOrNull(next)
    }

    fun playVideo() {
        val length = player.duration
        if (length > 0 && player.currentPosition >= length - 150) player.seekTo(0)
        player.play()
    }

    fun settlePage(raw: Float, velocityX: Float, velocityY: Float, width: Float) {
        val flick = abs(velocityX) > flickPx && abs(velocityX) > abs(velocityY)
        val far = abs(raw) > width * 0.22f
        val direction = if (flick) {
            if (velocityX < 0f) 1 else -1
        } else if (raw < 0f) {
            1
        } else {
            -1
        }
        val targetPhoto = if (flick || far) neighbor(direction) else null
        if (targetPhoto == null && (flick || far) && direction > 0) model.loadMore()
        val target = when {
            targetPhoto == null -> 0f
            direction > 0 -> -width
            else -> width
        }
        val token = ++turn.token
        turn.job = scope.launch {
            try {
                animate(
                    initialValue = slide,
                    targetValue = target,
                    animationSpec = tween(220, easing = FastOutSlowInEasing),
                ) { value, _ ->
                    if (token != turn.token) throw CancellationException()
                    slide = value
                }
            } catch (_: CancellationException) {
                return@launch
            }
            if (token != turn.token || targetPhoto == null) return@launch
            currentId = targetPhoto.id
            zoom = 1f
            pan = Offset.Zero
            pull = 0f
            slide = 0f
        }
    }

    var pendingWriteSave by remember { mutableStateOf(false) }
    val writeLauncher = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        if (granted) pendingWriteSave = true else failure = "保存到相册失败：没有写入相册的权限"
    }
    LaunchedEffect(pendingWriteSave) {
        if (!pendingWriteSave) return@LaunchedEffect
        val subject = item
        saving = true
        failure = null
        try {
            val result = model.saveToLibrary(subject) {
                progress = it.toFloat()
                status = "正在保存到相册"
            }
            status = ""
            notice = when {
                result == PhotoArchive.Saved.Separate -> "设备未能合成动态照片，已分别保存原图和视频"
                subject.kind == PhotoKind.Live -> "已保存到相册，按住即可播放实况"
                else -> "已保存到相册"
            }
            haptic.performHapticFeedback(androidx.compose.ui.hapticfeedback.HapticFeedbackType.LongPress)
        } catch (_: CancellationException) {
        } catch (error: Exception) {
            status = ""
            failure = error.message
        } finally {
            saving = false
            pendingWriteSave = false
        }
    }

    val cover = (1f - pull / with(density) { 480.dp.toPx() }).coerceIn(0.2f, 1f)
    Box(
        Modifier
            .fillMaxSize()
            .background(colors.bg.copy(alpha = cover))
            .pointerInput(currentId) {
                val lockPx = 12.dp.toPx()
                val dismissPx = 120.dp.toPx()
                var lastTap = 0L
                awaitEachGesture {
                    val down = awaitFirstDown(requireUnconsumed = false)
                    turn.token += 1
                    turn.job?.cancel()
                    val origin = slide
                    val tracker = VelocityTracker()
                    tracker.addPosition(down.uptimeMillis, down.position)
                    val start = down.position
                    var mode = 0
                    var axis = 0
                    var total = Offset.Zero
                    var pinchStart = 0f
                    var fingerDown = true
                    val panOrigin = pan
                    val zoomOrigin = zoom
                    val viewWidth = size.width.toFloat()
                    val holdJob = if (item.kind == PhotoKind.Live) {
                        scope.launch {
                            delay(200)
                            if (fingerDown && mode == 0) {
                                mode = 2
                                hold(true)
                            }
                        }
                    } else {
                        null
                    }
                    try {
                    while (true) {
                        val event = awaitPointerEvent()
                        val pressed = event.changes.filter { it.pressed }
                        if (pressed.isEmpty()) {
                            fingerDown = false
                            holdJob?.cancel()
                            if (mode == 2) hold(false)
                            else if (mode == 1) {
                                if (zoom > 1.04f) {
                                    pan = clampedPan(panOrigin + total, zoom, viewWidth)
                                } else if (axis == 2 && total.y > dismissPx && total.y > abs(total.x)) {
                                    onDismiss()
                                } else if (axis == 1) {
                                    val velocity = tracker.calculateVelocity()
                                    settlePage(origin + total.x, velocity.x, velocity.y, viewWidth)
                                } else if (slide != 0f) {
                                    settlePage(origin + total.x, 0f, 0f, viewWidth)
                                } else {
                                    pull = 0f
                                }
                            } else if (mode == 3) {
                                if (zoom < 1.05f) {
                                    zoom = 1f
                                    pan = Offset.Zero
                                }
                            } else if (mode == 0) {
                                val now = System.currentTimeMillis()
                                if (now - lastTap < 280) {
                                    lastTap = 0
                                    if (zoom > 1.04f) {
                                        zoom = 1f
                                        pan = Offset.Zero
                                    } else {
                                        zoom = 2.8f
                                    }
                                } else {
                                    lastTap = now
                                    chrome = !chrome
                                }
                            }
                            break
                        }
                        if (pressed.size >= 2) {
                            holdJob?.cancel()
                            if (mode == 2) hold(false)
                            val distance = (pressed[0].position - pressed[1].position).getDistance().coerceAtLeast(1f)
                            if (mode != 3) {
                                mode = 3
                                pinchStart = distance
                            } else {
                                zoom = (zoomOrigin * distance / pinchStart).coerceIn(1f, 5f)
                                if (zoom <= 1.02f) pan = Offset.Zero
                            }
                            pressed.forEach { it.consume() }
                            continue
                        }
                        total = pressed[0].position - start
                        tracker.addPosition(pressed[0].uptimeMillis, pressed[0].position)
                        if (mode == 0 && total.getDistance() > lockPx) {
                            holdJob?.cancel()
                            mode = 1
                            axis = if (abs(total.x) > abs(total.y)) 1 else 2
                        }
                        if (mode == 1) {
                            if (zoom > 1.04f) {
                                pan = clampedPan(panOrigin + total, zoom, viewWidth)
                            } else if (axis == 1) {
                                pull = 0f
                                val raw = origin + total.x
                                val dest = if (raw < 0f) neighbor(1) else neighbor(-1)
                                slide = if (dest == null) raw * 0.28f else raw
                            } else if (axis == 2 && total.y > 0) {
                                slide = 0f
                                pull = total.y
                            }
                            pressed[0].consume()
                        }
                    }
                    } finally {
                        fingerDown = false
                        holdJob?.cancel()
                        if (mode == 2) hold(false)
                    }
                }
            },
    ) {
        val showVideo = videoUrl != null || (liveUrl != null && liveSurface)
        Box(Modifier.fillMaxSize().clipToBounds()) {
        BoxWithConstraints(Modifier.fillMaxSize()) {
            val pageWidth = maxWidth
            Box(
                Modifier
                    .requiredWidth(pageWidth * 3)
                    .fillMaxHeight()
                    .offset(x = -pageWidth)
                    .graphicsLayer { translationX = slide },
            ) {
            neighbor(-1)?.let { photo ->
                NeighborStill(
                    stills[photo.id] ?: model.thumbnails.images[photo.id],
                    Modifier.requiredWidth(pageWidth).fillMaxHeight().align(Alignment.CenterStart),
                )
            }
            neighbor(1)?.let { photo ->
                NeighborStill(
                    stills[photo.id] ?: model.thumbnails.images[photo.id],
                    Modifier.requiredWidth(pageWidth).fillMaxHeight().align(Alignment.CenterEnd),
                )
            }
        Box(
            Modifier
                .requiredWidth(pageWidth)
                .fillMaxHeight()
                .align(Alignment.Center)
                .graphicsLayer {
                    scaleX = zoom
                    scaleY = zoom
                    translationX = pan.x
                    translationY = pan.y + pull
                },
            contentAlignment = Alignment.Center,
        ) {
            val bitmap = stills[item.id] ?: model.thumbnails.images[item.id]
            val frameRatio = when {
                bitmap != null && bitmap.height > 0 -> bitmap.width.toFloat() / bitmap.height
                player.videoSize.height > 0 -> player.videoSize.width.toFloat() / player.videoSize.height
                else -> 0f
            }
            val frameModifier = if (item.kind == PhotoKind.Live && frameRatio > 0f) {
                Modifier.aspectRatio(frameRatio)
            } else {
                Modifier.fillMaxSize()
            }
            Box(frameModifier, contentAlignment = Alignment.Center) {
                if (bitmap != null) {
                    androidx.compose.foundation.Image(
                        bitmap,
                        contentDescription = null,
                        modifier = Modifier.fillMaxSize(),
                        contentScale = ContentScale.Fit,
                    )
                }
                if (item.kind == PhotoKind.Live && liveUrl != null) {
                    val tick = videoTick
                    val showLiveFrame = liveSurface
                    frameTarget.stillWidth = bitmap?.width ?: 0
                    frameTarget.stillHeight = bitmap?.height ?: 0
                    frameTarget.rotation = liveRotation
                    AndroidView(
                        factory = { viewContext ->
                            TextureView(viewContext).apply {
                                isOpaque = false
                                isClickable = false
                                isFocusable = false
                                alpha = 0f
                                setOnTouchListener { _, _ -> false }
                                frameTarget.orientKey = Int.MIN_VALUE
                                player.setVideoTextureView(this)
                                val upstream = surfaceTextureListener
                                surfaceTextureListener = object : TextureView.SurfaceTextureListener {
                                    override fun onSurfaceTextureAvailable(surface: android.graphics.SurfaceTexture, width: Int, height: Int) {
                                        upstream?.onSurfaceTextureAvailable(surface, width, height)
                                        orientLiveVideo(this@apply, player, frameTarget)
                                    }

                                    override fun onSurfaceTextureSizeChanged(surface: android.graphics.SurfaceTexture, width: Int, height: Int) {
                                        upstream?.onSurfaceTextureSizeChanged(surface, width, height)
                                        orientLiveVideo(this@apply, player, frameTarget)
                                    }

                                    override fun onSurfaceTextureDestroyed(surface: android.graphics.SurfaceTexture): Boolean {
                                        return upstream?.onSurfaceTextureDestroyed(surface) ?: true
                                    }

                                    override fun onSurfaceTextureUpdated(surface: android.graphics.SurfaceTexture) {
                                        upstream?.onSurfaceTextureUpdated(surface)
                                    }
                                }
                                addOnLayoutChangeListener { view, _, _, _, _, _, _, _, _ ->
                                    orientLiveVideo(view as TextureView, player, frameTarget)
                                }
                            }
                        },
                        update = { view ->
                            view.alpha = if (showLiveFrame) 1f else 0f
                            if (tick >= 0) orientLiveVideo(view, player, frameTarget)
                        },
                        onRelease = { player.clearVideoTextureView(it) },
                        modifier = Modifier.fillMaxSize().pointerInteropFilter { false },
                    )
                } else if (showVideo) {
                    AndroidView(
                        factory = { viewContext ->
                            PlayerView(viewContext).apply {
                                useController = false
                                this.player = player
                                resizeMode = AspectRatioFrameLayout.RESIZE_MODE_FIT
                                setShutterBackgroundColor(android.graphics.Color.TRANSPARENT)
                            }
                        },
                        update = { it.player = player },
                        onRelease = { it.player = null },
                        modifier = Modifier.fillMaxSize(),
                    )
                } else if (bitmap == null && failure == null) {
                    CircularProgressIndicator(color = colors.ink)
                }
            }
        }
            }
        }
        }
        if (item.kind == PhotoKind.Video && videoUrl != null && failure == null && started && !playing && !buffering && !scrubbing) {
            VideoCenterPlay(onClick = { playVideo() }, modifier = Modifier.align(Alignment.Center))
        } else if (item.kind == PhotoKind.Video && buffering) {
            VideoCenterBuffering(modifier = Modifier.align(Alignment.Center))
        }
        AnimatedVisibility(
            visible = chrome,
            enter = fadeIn(tween(120)),
            exit = fadeOut(tween(120)),
            modifier = Modifier.fillMaxSize(),
        ) {
            Column(Modifier.fillMaxSize().safeDrawingPadding()) {
                Box(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp)) {
                    val parts = YunCeFormat.viewerDate(item.displayDate)
                    Column(
                        Modifier.align(Alignment.Center).padding(horizontal = 88.dp),
                        horizontalAlignment = Alignment.CenterHorizontally,
                    ) {
                        Text(parts.first, color = colors.ink, fontSize = 15.sp, fontWeight = FontWeight.SemiBold, maxLines = 1)
                        Text(parts.second, color = colors.muted, fontSize = 12.sp, maxLines = 1)
                    }
                    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                        RoundAction(Icons.Filled.Close, "关闭", onClick = onDismiss)
                        Spacer(Modifier.weight(1f))
                        if (item.kind == PhotoKind.Live) {
                            Row(
                                Modifier.clip(CircleShape).background(colors.bg.copy(alpha = 0.72f)).padding(horizontal = 10.dp, vertical = 6.dp),
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                LiveMark(14.dp)
                                Spacer(Modifier.width(6.dp))
                                Text("实况", color = colors.ink, fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
                            }
                        } else {
                            Spacer(Modifier.size(36.dp))
                        }
                    }
                }
                Spacer(Modifier.weight(1f))
                Column(
                    Modifier
                        .fillMaxWidth()
                        .background(Brush.verticalGradient(listOf(Color.Transparent, colors.bg.copy(alpha = 0.92f))))
                        .padding(start = 18.dp, end = 18.dp, top = 18.dp, bottom = 12.dp),
                ) {
                    when {
                        notice != null -> Text(notice!!, color = colors.ink, fontSize = 14.sp, fontWeight = FontWeight.Medium, modifier = Modifier.fillMaxWidth(), textAlign = TextAlign.Center)
                        failure != null -> {
                            Text(failure!!, color = colors.danger, fontSize = 13.sp, textAlign = TextAlign.Center, modifier = Modifier.fillMaxWidth())
                            TextButton(onClick = { loadKey += 1 }) { Text("重试", color = colors.ink) }
                        }
                        status.isNotEmpty() -> {
                            Text(status, color = colors.muted, fontSize = 13.sp, modifier = Modifier.fillMaxWidth(), textAlign = TextAlign.Center)
                            LinearProgressIndicator(progress = { progress }, color = colors.live, trackColor = colors.elevated, modifier = Modifier.fillMaxWidth().padding(top = 8.dp))
                        }
                        else -> {
                            val caption = previewCaption(
                                item.kind,
                                stills[item.id] != null,
                                model.thumbnails.images[item.id] != null,
                                if (imageProgressFor == item.id) imageProgress else null,
                                if (item.kind == PhotoKind.Live && liveFor == item.id) liveBuffer else null,
                            )
                            if (caption != null) {
                                Text(caption, color = colors.muted, fontSize = 13.sp, textAlign = TextAlign.Center, modifier = Modifier.fillMaxWidth())
                            }
                        }
                    }
                    if (item.kind == PhotoKind.Video && videoUrl != null && failure == null && status.isEmpty()) {
                        VideoTransport(
                            playing = playing,
                            positionMs = if (scrubbing) scrub else position,
                            durationMs = duration,
                            enabled = duration > 0f,
                            onToggle = { if (player.isPlaying) player.pause() else playVideo() },
                            onScrubStart = {
                                val length = player.duration
                                val atEnd = length > 0 && player.currentPosition >= length - 150
                                resumeAfterScrub = player.isPlaying && !atEnd
                                player.pause()
                                scrubbing = true
                            },
                            onScrub = { scrub = it },
                            onScrubEnd = {
                                player.seekTo(scrub.toLong())
                                scrubbing = false
                                if (resumeAfterScrub) player.play()
                                resumeAfterScrub = false
                            },
                            modifier = Modifier.padding(top = 8.dp),
                        )
                    }
                    Row(
                        Modifier.fillMaxWidth().padding(top = 12.dp),
                        horizontalArrangement = Arrangement.SpaceEvenly,
                    ) {
                        RoundAction(
                            icon = DownloadIcon,
                            label = "保存到相册",
                            enabled = !saving,
                            onClick = {
                                if (Access.needsWritePermission(context)) {
                                    writeLauncher.launch(Manifest.permission.WRITE_EXTERNAL_STORAGE)
                                } else {
                                    pendingWriteSave = true
                                }
                            },
                        )
                        RoundAction(Icons.Filled.Delete, "删除") { confirmDelete = true }
                        RoundAction(Icons.Filled.Info, "详情") { showInfo = true }
                    }
                }
            }
        }
    }

    if (confirmDelete) {
        AlertDialog(
            onDismissRequest = { confirmDelete = false },
            title = { Text(if (item.kind == PhotoKind.Live) "从云册删除这张实况图？" else "从云册删除这个文件？") },
            text = { Text("手机相册里的原图不会受影响。") },
            confirmButton = {
                TextButton(onClick = {
                    confirmDelete = false
                    scope.launch {
                        try {
                            model.delete(item)
                            onDismiss()
                        } catch (error: Exception) {
                            failure = error.message
                        }
                    }
                }) { Text("删除") }
            },
            dismissButton = { TextButton(onClick = { confirmDelete = false }) { Text("取消") } },
        )
    }
    if (showInfo) {
        PhotoInfoSheet(item) { showInfo = false }
    }
}

private class PagerTurn {
    var token = 0
    var job: Job? = null
}

@Composable
private fun NeighborStill(bitmap: ImageBitmap?, modifier: Modifier) {
    Box(modifier, contentAlignment = Alignment.Center) {
        if (bitmap != null) {
            androidx.compose.foundation.Image(
                bitmap,
                contentDescription = null,
                modifier = Modifier.fillMaxSize(),
                contentScale = ContentScale.Fit,
            )
        }
    }
}

private class LiveFrameTarget {
    var stillWidth: Int = 0
    var stillHeight: Int = 0
    var rotation: Int = 0
    var orientKey: Int = Int.MIN_VALUE
}

private fun readVideoRotation(file: File): Int {
    val retriever = MediaMetadataRetriever()
    return try {
        retriever.setDataSource(file.absolutePath)
        val angle = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)?.toIntOrNull() ?: 0
        normalizeDegrees(angle)
    } catch (_: Exception) {
        0
    } finally {
        try {
            retriever.release()
        } catch (_: Exception) {
        }
    }
}

private fun normalizeDegrees(value: Int): Int = ((value % 360) + 360) % 360

private fun orientLiveVideo(view: TextureView, player: ExoPlayer, target: LiveFrameTarget) {
    val width = view.width
    val height = view.height
    if (width <= 0 || height <= 0) return
    val rotation = liveVideoRotation(player, target)
    val key = (width shl 16) xor height xor (rotation shl 2)
    if (target.orientKey == key) return
    target.orientKey = key
    val matrix = Matrix()
    if (rotation != 0) {
        val pivotX = width / 2f
        val pivotY = height / 2f
        matrix.postRotate(rotation.toFloat(), pivotX, pivotY)
        val rotated = RectF()
        matrix.mapRect(rotated, RectF(0f, 0f, width.toFloat(), height.toFloat()))
        matrix.postScale(width / rotated.width(), height / rotated.height(), pivotX, pivotY)
    }
    view.setTransform(matrix)
}

private fun liveVideoRotation(player: ExoPlayer, target: LiveFrameTarget): Int {
    // The decoder is given the container rotation and draws an upright frame.
    // Rotating the TextureView by that same angle turns the picture another 90 degrees.
    if (normalizeDegrees(player.videoFormat?.rotationDegrees ?: 0) != 0) return 0
    val fromFile = normalizeDegrees(target.rotation)
    if (fromFile != 0) return fromFile
    return inferredRotation(player, target)
}

private fun inferredRotation(player: ExoPlayer, target: LiveFrameTarget): Int {
    val stillW = target.stillWidth
    val stillH = target.stillHeight
    if (stillW <= 0 || stillH <= 0) return 0
    val format = player.videoFormat
    val bufferW: Int
    val bufferH: Int
    if (format != null && format.width > 0 && format.height > 0) {
        bufferW = format.width
        bufferH = format.height
    } else if (player.videoSize.width > 0 && player.videoSize.height > 0) {
        bufferW = player.videoSize.width
        bufferH = player.videoSize.height
    } else {
        return 0
    }
    val stillPortrait = stillH > stillW
    val bufferPortrait = bufferH > bufferW
    return if (stillPortrait != bufferPortrait) 90 else 0
}

private fun clampedPan(proposed: Offset, zoom: Float, width: Float): Offset {
    val limitX = max(0f, (zoom - 1f) * width / 2f)
    val limitY = max(0f, (zoom - 1f) * width * 1.4f / 2f)
    return Offset(
        proposed.x.coerceIn(-limitX, limitX),
        proposed.y.coerceIn(-limitY, limitY),
    )
}

@Composable
private fun VideoCenterPlay(onClick: () -> Unit, modifier: Modifier = Modifier) {
    val colors = palette()
    Box(
        modifier
            .size(68.dp)
            .clip(CircleShape)
            .background(colors.bg.copy(alpha = 0.72f))
            .clickable(role = Role.Button, onClick = onClick),
        contentAlignment = Alignment.Center,
    ) {
        Icon(
            Icons.Filled.PlayArrow,
            contentDescription = "播放",
            tint = colors.ink,
            modifier = Modifier.size(28.dp).offset(x = 2.dp),
        )
    }
}

@Composable
private fun VideoCenterBuffering(modifier: Modifier = Modifier) {
    val colors = palette()
    Box(
        modifier
            .size(68.dp)
            .clip(CircleShape)
            .background(colors.bg.copy(alpha = 0.72f)),
        contentAlignment = Alignment.Center,
    ) {
        CircularProgressIndicator(
            modifier = Modifier.size(28.dp),
            color = colors.ink,
            strokeWidth = 2.5.dp,
        )
    }
}

@Composable
private fun VideoTransport(
    playing: Boolean,
    positionMs: Float,
    durationMs: Float,
    enabled: Boolean,
    onToggle: () -> Unit,
    onScrubStart: () -> Unit,
    onScrub: (Float) -> Unit,
    onScrubEnd: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = palette()
    val span = durationMs.coerceAtLeast(1f)
    var scrubbing by remember { mutableStateOf(false) }
    Row(
        modifier = modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        Box(
            Modifier
                .size(36.dp)
                .clip(CircleShape)
                .background(colors.elevated)
                .clickable(role = Role.Button, onClick = onToggle),
            contentAlignment = Alignment.Center,
        ) {
            Icon(
                if (playing) PauseIcon else Icons.Filled.PlayArrow,
                contentDescription = if (playing) "暂停" else "播放",
                tint = colors.ink,
                modifier = Modifier
                    .size(16.dp)
                    .then(if (playing) Modifier else Modifier.offset(x = 1.dp)),
            )
        }
        Text(
            YunCeFormat.videoClock(positionMs / 1000.0),
            color = colors.muted,
            fontSize = 12.sp,
            fontWeight = FontWeight.Medium,
            fontFamily = FontFamily.Monospace,
            textAlign = TextAlign.End,
            modifier = Modifier.widthIn(min = 36.dp),
        )
        Slider(
            value = positionMs.coerceIn(0f, span),
            onValueChange = {
                if (!scrubbing) {
                    scrubbing = true
                    onScrubStart()
                }
                onScrub(it)
            },
            onValueChangeFinished = {
                scrubbing = false
                onScrubEnd()
            },
            enabled = enabled,
            valueRange = 0f..span,
            modifier = Modifier.weight(1f),
            colors = SliderDefaults.colors(
                thumbColor = colors.ink,
                activeTrackColor = colors.ink,
                inactiveTrackColor = colors.ink.copy(alpha = 0.22f),
                disabledThumbColor = colors.ink.copy(alpha = 0.35f),
                disabledActiveTrackColor = colors.ink.copy(alpha = 0.35f),
                disabledInactiveTrackColor = colors.ink.copy(alpha = 0.12f),
            ),
        )
        Text(
            YunCeFormat.videoClock(durationMs / 1000.0),
            color = colors.muted,
            fontSize = 12.sp,
            fontWeight = FontWeight.Medium,
            fontFamily = FontFamily.Monospace,
            textAlign = TextAlign.Start,
            modifier = Modifier.widthIn(min = 36.dp),
        )
    }
}

@Composable
private fun RoundAction(
    icon: androidx.compose.ui.graphics.vector.ImageVector,
    label: String,
    enabled: Boolean = true,
    onClick: () -> Unit,
) {
    val colors = palette()
    IconButton(onClick = onClick, enabled = enabled) {
        Box(
            Modifier.size(52.dp).clip(RoundedCornerShape(14.dp)).background(colors.elevated),
            contentAlignment = Alignment.Center,
        ) {
            if (label == "保存到相册" && !enabled) {
                CircularProgressIndicator(Modifier.size(18.dp), color = colors.ink, strokeWidth = 2.dp)
            } else {
                Icon(icon, contentDescription = label, tint = colors.ink)
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun PhotoInfoSheet(photo: CloudPhoto, onDismiss: () -> Unit) {
    val colors = palette()
    val context = LocalContext.current
    var place by remember { mutableStateOf<String?>(null) }
    var region by remember { mutableStateOf<String?>(null) }
    val latitude = photo.latitude
    val longitude = photo.longitude
    LaunchedEffect(photo.id) {
        if (latitude == null || longitude == null) return@LaunchedEffect
        val lines = withContext(Dispatchers.IO) {
            try {
                val geocoder = Geocoder(context, Locale.CHINA)
                @Suppress("DEPRECATION")
                val mark = geocoder.getFromLocation(latitude, longitude, 1)?.firstOrNull() ?: return@withContext null
                val title = mark.featureName ?: mark.thoroughfare ?: mark.locality ?: ""
                val parts = listOf(mark.subLocality, mark.locality, mark.adminArea, mark.countryName)
                    .filter { !it.isNullOrEmpty() && it != title }
                    .distinct()
                title to parts.joinToString(" ")
            } catch (_: Exception) {
                null
            }
        }
        if (lines != null) {
            if (lines.first.isNotEmpty()) place = lines.first
            region = lines.second.ifEmpty { null }
        }
    }
    ModalBottomSheet(onDismissRequest = onDismiss, containerColor = colors.bg) {
        Column(Modifier.fillMaxWidth().padding(horizontal = 22.dp, vertical = 8.dp)) {
            Row {
                Text("信息", color = colors.ink, fontSize = 20.sp, fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f))
                TextButton(onClick = onDismiss) { Text("完成", color = colors.ink) }
            }
            if (latitude != null && longitude != null) {
                PlaceMap(latitude, longitude)
                Spacer(Modifier.height(12.dp))
                val label = place ?: YunCeFormat.coordinateText(latitude, longitude)
                Text("位置", color = colors.muted, fontSize = 12.sp)
                Text(label, color = colors.ink, modifier = Modifier.padding(bottom = 4.dp))
                if (region != null) Text(region!!, color = colors.muted, fontSize = 14.sp)
                TextButton(onClick = {
                    val uri = Uri.parse("geo:$latitude,$longitude?q=$latitude,$longitude")
                    context.startActivity(Intent(Intent.ACTION_VIEW, uri))
                }) { Text("在地图中打开", color = colors.ink) }
            }
            InfoLine("类型", photo.kind.title)
            if (photo.width > 0 && photo.height > 0) {
                Row(Modifier.fillMaxWidth()) {
                    Column(Modifier.weight(1f)) { InfoLine("尺寸", "${photo.width} × ${photo.height}") }
                    Column(Modifier.weight(1f)) { InfoLine("大小", YunCeFormat.fileSize(photo.byteSize)) }
                }
            } else {
                InfoLine("大小", YunCeFormat.fileSize(photo.byteSize))
            }
            if (photo.duration != null && photo.duration > 0) InfoLine("时长", YunCeFormat.duration(photo.duration))
            InfoLine("时间", YunCeFormat.fullDate(photo.displayDate, weekday = true))
            if (photo.imageFilename != null) InfoLine("静图", photo.imageFilename)
            if (photo.videoFilename != null) InfoLine(if (photo.kind == PhotoKind.Live) "实况视频" else "视频", photo.videoFilename)
            Spacer(Modifier.height(28.dp))
        }
    }
}

@Composable
private fun PlaceMap(latitude: Double, longitude: Double) {
    androidx.compose.runtime.key(latitude, longitude) {
        PlaceMapView(latitude, longitude)
    }
}

@Composable
private fun PlaceMapView(latitude: Double, longitude: Double) {
    val mapHolder = remember { androidx.compose.runtime.mutableStateOf<org.osmdroid.views.MapView?>(null) }
    DisposableEffect(Unit) {
        onDispose {
            mapHolder.value?.onPause()
            mapHolder.value?.onDetach()
            mapHolder.value = null
        }
    }
    AndroidView(
        factory = { viewContext ->
            org.osmdroid.views.MapView(viewContext).apply {
                setTileSource(org.osmdroid.tileprovider.tilesource.TileSourceFactory.MAPNIK)
                setMultiTouchControls(true)
                val center = org.osmdroid.util.GeoPoint(latitude, longitude)
                val marker = org.osmdroid.views.overlay.Marker(this)
                marker.position = center
                marker.setAnchor(org.osmdroid.views.overlay.Marker.ANCHOR_CENTER, org.osmdroid.views.overlay.Marker.ANCHOR_BOTTOM)
                marker.title = "拍摄位置"
                marker.setDefaultIcon()
                overlays.add(marker)
                var fitted = false
                addOnLayoutChangeListener { view, _, _, _, _, _, _, _, _ ->
                    if (fitted || view.width <= 0 || view.height <= 0) return@addOnLayoutChangeListener
                    fitted = true
                    zoomToBoundingBox(mapSpan(latitude, longitude), false)
                }
                onResume()
                mapHolder.value = this
            }
        },
        modifier = Modifier.fillMaxWidth().height(220.dp).clip(RoundedCornerShape(16.dp)),
    )
}

private fun mapSpan(latitude: Double, longitude: Double): org.osmdroid.util.BoundingBox {
    val north = latitude + 400.0 / 111_320.0
    val south = latitude - 400.0 / 111_320.0
    val lonScale = (111_320.0 * kotlin.math.cos(Math.toRadians(latitude))).coerceAtLeast(1.0)
    val east = longitude + 400.0 / lonScale
    val west = longitude - 400.0 / lonScale
    return org.osmdroid.util.BoundingBox(north, east, south, west)
}

@Composable
private fun InfoLine(title: String, value: String) {
    Column(Modifier.fillMaxWidth().padding(vertical = 6.dp)) {
        Text(title, color = palette().muted, fontSize = 12.sp)
        Text(value, color = palette().ink)
    }
}
