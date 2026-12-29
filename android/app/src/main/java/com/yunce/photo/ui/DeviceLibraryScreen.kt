package com.yunce.photo.ui

import android.content.ContentUris
import android.content.Context
import android.graphics.Bitmap
import android.net.Uri
import android.os.Build
import android.os.ParcelFileDescriptor
import android.provider.MediaStore
import android.util.Size
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.grid.rememberLazyGridState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.referentialEqualityPolicy
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.yunce.photo.media.LibraryAccess
import com.yunce.photo.media.MotionPhoto
import com.yunce.photo.model.AppModel
import com.yunce.photo.model.PhotoKind
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import kotlin.coroutines.coroutineContext

private class DeviceMedia(val uri: Uri, val video: Boolean) {
    // 仅缓存当前相册列表里看过的项目。刷新列表后，同一 URI 的内容也可能变化。
    var kind: PhotoKind? = if (video) PhotoKind.Video else null
}

private val motionChecks = Semaphore(2)

@Composable
fun DeviceLibraryScreen(
    model: AppModel,
    visible: Boolean,
    onCancel: () -> Unit,
    onUpload: (List<String>) -> Unit,
) {
    if ((!visible && !model.preloadLibrary) || model.libraryAccess == LibraryAccess.None) return
    val colors = palette()
    val context = LocalContext.current
    var items by remember { mutableStateOf<List<DeviceMedia>?>(null, referentialEqualityPolicy()) }
    val selection = remember(visible) { androidx.compose.runtime.mutableStateMapOf<Uri, Boolean>() }
    var inverted by remember(visible) { mutableStateOf(false) }
    var preparing by remember(visible) { mutableStateOf(false) }
    val revision = model.libraryRevision
    var ready by remember(revision) { mutableStateOf(false) }
    var failed by remember(revision) { mutableStateOf(false) }
    // 预读与选择页共用一次查询。只在内存中保留 URI 和类型，缩略图仍由可见格子请求。
    LaunchedEffect(revision) {
        val previous = items
        val loaded = try {
            withContext(Dispatchers.IO) { loadDeviceMedia(context) }
        } catch (_: RuntimeException) {
            coroutineContext.ensureActive()
            failed = true
            return@LaunchedEffect
        }
        if (previous != null && (inverted || selection.isNotEmpty())) {
            val recorded = selection.toMap().keys
            val all = inverted
            val updated = withContext(Dispatchers.Default) {
                refreshedSelection(previous.asSequence().map { it.uri }, loaded.asSequence().map { it.uri }, recorded, all)
            }
            selection.clear()
            selection.putAll(updated)
        }
        items = loaded
        ready = true
    }
    if (!visible) return
    val limited = model.libraryAccess == LibraryAccess.Limited
    val scope = rememberCoroutineScope()
    val grid = rememberLazyGridState()
    BackHandler(onBack = onCancel)
    val current = if (ready) items else null
    val media = current.orEmpty()
    val count = if (current == null) 0 else if (inverted) media.size - selection.size else selection.size
    val allSelected = media.isNotEmpty() && count == media.size
    val selectionLabel = when {
        media.isEmpty() -> ""
        count == 0 -> "共 ${media.size} 项"
        else -> "已选 ${count}"
    }
    Column(Modifier.fillMaxSize().safeDrawingPadding().background(colors.bg)) {
        Row(Modifier.fillMaxWidth().padding(horizontal = 4.dp, vertical = 2.dp), verticalAlignment = Alignment.CenterVertically) {
            TextButton(onClick = onCancel) { Text("取消", color = colors.ink) }
            Column(Modifier.weight(1f), horizontalAlignment = Alignment.CenterHorizontally) {
                Text(
                    if (limited) "已授权的照片和视频" else "全部照片和视频",
                    color = colors.ink,
                    fontSize = 17.sp,
                    fontWeight = FontWeight.SemiBold,
                    textAlign = TextAlign.Center,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                if (selectionLabel.isNotEmpty()) {
                    Text(selectionLabel, color = colors.muted, fontSize = 12.sp, maxLines = 1)
                }
            }
            TextButton(
                onClick = {
                    inverted = !allSelected
                    selection.clear()
                },
                enabled = media.isNotEmpty() && !preparing,
            ) {
                Text(if (allSelected) "取消全选" else "全选", color = if (media.isEmpty()) colors.muted else colors.ink)
            }
        }
        if (limited) {
            TextButton(onClick = { context.startActivity(librarySettingsIntent(context)) }, modifier = Modifier.align(Alignment.CenterHorizontally)) {
                Text("仅显示已授权的项目，去设置管理权限", color = colors.ink, fontSize = 13.sp)
            }
        }
        if (media.isNotEmpty()) {
            Text(
                "长按并拖动可连选或取消选择",
                color = colors.muted,
                fontSize = 12.sp,
                textAlign = TextAlign.Center,
                modifier = Modifier.fillMaxWidth().padding(bottom = 8.dp),
            )
        }
        Box(Modifier.weight(1f).fillMaxWidth()) {
            when (val loaded = current) {
                null -> {
                    Column(Modifier.fillMaxSize(), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.Center) {
                        if (failed) {
                            Text("无法读取相册", color = colors.muted, fontSize = 14.sp)
                            TextButton(onClick = model::refreshLibraryAccess) { Text("重试") }
                        } else {
                            CircularProgressIndicator(color = colors.live)
                            Text("正在读取", color = colors.muted, fontSize = 14.sp, modifier = Modifier.padding(top = 12.dp))
                        }
                    }
                }
                emptyList<DeviceMedia>() -> {
                    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                        Text(if (limited) "还没有可访问的照片或视频" else "相册里没有照片或视频", color = colors.muted, fontSize = 15.sp)
                    }
                }
                else -> {
                    val haptic = LocalHapticFeedback.current
                    LazyVerticalGrid(
                        columns = GridCells.Adaptive(108.dp),
                        state = grid,
                        modifier = Modifier.fillMaxSize().pointerInput(loaded, inverted, preparing) {
                            if (preparing) return@pointerInput
                            dragSelect(grid) { anchor ->
                                haptic.performHapticFeedback(HapticFeedbackType.LongPress)
                                SelectionRange(anchor, selection) { loaded[it].uri }
                            }
                        },
                        horizontalArrangement = Arrangement.spacedBy(2.dp),
                        verticalArrangement = Arrangement.spacedBy(2.dp),
                    ) {
                        items(loaded, key = { it.uri.toString() }) { item ->
                            DeviceCell(
                                item = item,
                                selected = inverted != selection.containsKey(item.uri),
                                onClick = {
                                    if (!preparing && selection.remove(item.uri) == null) selection[item.uri] = true
                                },
                            )
                        }
                    }
                }
            }
        }
        if (media.isNotEmpty()) {
            Box(Modifier.fillMaxWidth().height(1.dp).background(colors.line))
            Box(Modifier.padding(horizontal = 18.dp, vertical = 12.dp)) {
                LiveButton(
                    text = if (count == 0) "上传" else "上传 ${count} 项",
                    enabled = count > 0 && !preparing,
                    onClick = {
                        preparing = true
                        val exceptions = selection.toMap()
                        val all = inverted
                        scope.launch {
                            val ids = withContext(Dispatchers.Default) {
                                media.mapNotNull { item ->
                                    if (all != exceptions.containsKey(item.uri)) item.uri.toString() else null
                                }
                            }
                            if (revision == model.libraryRevision) onUpload(ids) else preparing = false
                        }
                    },
                )
            }
        }
    }
}

@Composable
private fun DeviceCell(item: DeviceMedia, selected: Boolean, onClick: () -> Unit) {
    val colors = palette()
    val context = LocalContext.current
    var bitmap by remember(item) { mutableStateOf<Bitmap?>(null) }
    var kind by remember(item) { mutableStateOf(item.kind ?: PhotoKind.Image) }
    LaunchedEffect(item) {
        bitmap = withContext(Dispatchers.IO) {
            runCatching { loadDeviceThumb(context, item) }.getOrNull()
        }
        if (item.kind == null) {
            val detected = motionChecks.withPermit {
                withContext(Dispatchers.IO) { detectPhotoKind(context, item.uri) }
            }
            if (detected != null) {
                item.kind = detected
                kind = detected
            }
        }
    }
    Box(
        Modifier
            .aspectRatio(1f)
            .background(colors.elevated)
            .semantics { contentDescription = kind.title }
            .toggleable(value = selected, role = Role.Checkbox) { onClick() },
    ) {
        val image = bitmap
        if (image != null) {
            Image(image.asImageBitmap(), contentDescription = null, modifier = Modifier.fillMaxSize(), contentScale = ContentScale.Crop)
        }
        SelectionOverlay(selected)
        if (kind != PhotoKind.Image) {
            Row(
                modifier = Modifier
                    .align(Alignment.BottomStart)
                    .padding(6.dp)
                    .clip(RoundedCornerShape(6.dp))
                    .background(colors.bg.copy(alpha = 0.82f))
                    .padding(horizontal = 6.dp, vertical = 4.dp)
                    .clearAndSetSemantics { },
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(3.dp),
            ) {
                if (kind == PhotoKind.Live) {
                    LiveMark(12.dp)
                } else {
                    Icon(Icons.Filled.PlayArrow, null, tint = colors.ink, modifier = Modifier.size(12.dp))
                }
                Text(
                    if (kind == PhotoKind.Live) "实况" else "视频",
                    color = colors.ink, fontSize = 11.sp, fontWeight = FontWeight.SemiBold, maxLines = 1,
                )
            }
        }
    }
}

private fun detectPhotoKind(context: Context, uri: Uri): PhotoKind? {
    return try {
        val descriptor = context.contentResolver.openFileDescriptor(uri, "r") ?: return null
        ParcelFileDescriptor.AutoCloseInputStream(descriptor).use { stream ->
            if (MotionPhoto.spanOf(stream.channel) != null) PhotoKind.Live else PhotoKind.Image
        }
    } catch (_: Exception) {
        // 授权变化或原件暂不可读时仍保留缩略图，不缓存本次结果。
        null
    }
}

private suspend fun loadDeviceMedia(context: Context): List<DeviceMedia> {
    val uri = MediaStore.Files.getContentUri("external")
    val projection = arrayOf(
        MediaStore.Files.FileColumns._ID,
        MediaStore.Files.FileColumns.MEDIA_TYPE,
    )
    val selection = buildString {
        append("(")
        append(MediaStore.Files.FileColumns.MEDIA_TYPE)
        append("=? OR ")
        append(MediaStore.Files.FileColumns.MEDIA_TYPE)
        append("=?)")
        if (Build.VERSION.SDK_INT >= 29) {
            append(" AND ")
            append(MediaStore.MediaColumns.IS_PENDING)
            append("=0")
        }
        if (Build.VERSION.SDK_INT >= 30) {
            append(" AND ")
            append(MediaStore.MediaColumns.IS_TRASHED)
            append("=0")
        }
    }
    val args = arrayOf(
        MediaStore.Files.FileColumns.MEDIA_TYPE_IMAGE.toString(),
        MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO.toString(),
    )
    val sort = "${MediaStore.Files.FileColumns.DATE_ADDED} DESC, ${MediaStore.Files.FileColumns._ID} DESC"
    val found = mutableListOf<DeviceMedia>()
    context.contentResolver.query(uri, projection, selection, args, sort)?.use { cursor ->
        val idColumn = cursor.getColumnIndexOrThrow(MediaStore.Files.FileColumns._ID)
        val typeColumn = cursor.getColumnIndexOrThrow(MediaStore.Files.FileColumns.MEDIA_TYPE)
        while (cursor.moveToNext()) {
            coroutineContext.ensureActive()
            val id = cursor.getLong(idColumn)
            val video = cursor.getInt(typeColumn) == MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO
            val collection = if (video) {
                MediaStore.Video.Media.EXTERNAL_CONTENT_URI
            } else {
                MediaStore.Images.Media.EXTERNAL_CONTENT_URI
            }
            found += DeviceMedia(ContentUris.withAppendedId(collection, id), video)
        }
    } ?: error("无法读取相册")
    return found
}

private fun loadDeviceThumb(context: Context, item: DeviceMedia): Bitmap? {
    if (Build.VERSION.SDK_INT >= 29) {
        return context.contentResolver.loadThumbnail(item.uri, Size(256, 256), null)
    }
    val id = ContentUris.parseId(item.uri)
    @Suppress("DEPRECATION")
    return if (item.video) {
        MediaStore.Video.Thumbnails.getThumbnail(
            context.contentResolver,
            id,
            MediaStore.Video.Thumbnails.MINI_KIND,
            null,
        )
    } else {
        MediaStore.Images.Thumbnails.getThumbnail(
            context.contentResolver,
            id,
            MediaStore.Images.Thumbnails.MINI_KIND,
            null,
        )
    }
}
