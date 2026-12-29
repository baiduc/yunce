package com.yunce.photo.ui

import android.Manifest
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.Settings
import android.widget.Toast
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.SnackbarDuration
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.SnackbarResult
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.material3.pulltorefresh.PullToRefreshDefaults
import androidx.compose.material3.pulltorefresh.rememberPullToRefreshState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.zIndex
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.rememberLazyGridState
import androidx.compose.runtime.snapshotFlow
import com.yunce.photo.media.Access
import com.yunce.photo.media.LibraryAccess
import kotlinx.coroutines.launch
import com.yunce.photo.model.AppModel
import com.yunce.photo.model.CloudPhoto
import com.yunce.photo.model.LibraryAction
import com.yunce.photo.model.LibraryFilter
import com.yunce.photo.model.PhotoKind
import com.yunce.photo.model.UploadDevice

internal fun librarySettingsIntent(context: Context) =
    Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", context.packageName, null))

@OptIn(ExperimentalMaterial3Api::class, ExperimentalFoundationApi::class)
@Composable
fun LibraryScreen(model: AppModel) {
    val colors = palette()
    val context = LocalContext.current
    var opened by remember { mutableStateOf<CloudPhoto?>(null) }
    var showSettings by remember { mutableStateOf(false) }
    var showUploads by remember { mutableStateOf(false) }
    var showDenied by remember { mutableStateOf(false) }
    var showDevice by remember { mutableStateOf(false) }
    val selection = model.selection
    val writePermission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        if (granted) {
            model.confirmSelection(LibraryAction.Download)
        } else {
            selection.dismissRequest()
            Toast.makeText(context, "未获得写入相册的权限，已保留所选项目", Toast.LENGTH_LONG).show()
        }
    }
    val permissionLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestMultiplePermissions(),
    ) {
        model.refreshLibraryAccess()
        if (model.libraryAccess != LibraryAccess.None) showDevice = true else showDenied = true
    }
    val permissionSettings = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) {
        model.refreshLibraryAccess()
        showDevice = model.libraryAccess != LibraryAccess.None
    }
    LaunchedEffect(model.libraryAccess) {
        if (showDevice && model.libraryAccess == LibraryAccess.None) {
            showDevice = false
            showDenied = true
        }
    }
    DeviceLibraryScreen(
        model = model,
        visible = showDevice,
        onCancel = { showDevice = false },
        onUpload = { ids ->
            showDevice = false
            if (ids.isNotEmpty()) model.enqueue(ids)
        },
    )
    if (showDevice) return
    BackHandler(enabled = selection.active && !selection.locked) { selection.clear() }

    Column(Modifier.fillMaxSize().safeDrawingPadding().background(colors.bg)) {
        if (selection.active) {
            SelectionHeader(
                count = selection.count,
                allLoadedSelected = selection.count == model.photos.size,
                hasMore = model.nextBefore != null,
                onCancel = selection::clear,
                onSelectAll = { selection.toggleAll(model.photos) },
            )
        } else {
            Row(
                Modifier.fillMaxWidth().padding(start = 18.dp, top = 8.dp, end = 18.dp, bottom = 14.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Column(Modifier.weight(1f)) {
                    Text("云册", color = colors.ink, fontSize = 34.sp, fontWeight = FontWeight.SemiBold, fontFamily = FontFamily.Serif)
                    Text(
                        if (model.total == 0) "把自己的照片放在这里" else "${model.total} 张 · ${model.liveCount} 张实况",
                        color = colors.muted,
                        fontSize = 14.sp,
                    )
                }
                CircleIconButton(Icons.Filled.Add, "上传照片") {
                    val access = Access.library(context)
                    if (access != model.libraryAccess) model.refreshLibraryAccess()
                    if (access != LibraryAccess.None) {
                        showDevice = true
                    } else {
                        val needed = Access.requestLibrary(context, includeNotifications = true)
                        if (needed.isEmpty()) showDenied = true else permissionLauncher.launch(needed)
                    }
                }
                Spacer(Modifier.size(8.dp))
                CircleIconButton(Icons.Filled.Settings, "设置") { showSettings = true }
            }
        }
        Row(
            Modifier.horizontalScroll(rememberScrollState())
                .alpha(if (selection.active) 0.55f else 1f)
                .padding(start = 18.dp, end = 18.dp, bottom = 12.dp),
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            LibraryFilter.entries.forEach { item ->
                val selected = model.filter == item
                val labelColor = if (selected) colors.onLive else colors.ink
                val bg = if (selected) colors.live else colors.bg
                Row(
                    Modifier
                        .clip(CircleShape)
                        .background(bg)
                        .border(1.dp, if (selected) colors.live else colors.line, CircleShape)
                        .combinedClickable(enabled = !selection.active, onClick = { model.selectFilter(item) })
                        .padding(horizontal = 12.dp, vertical = 7.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    if (item == LibraryFilter.Live) {
                        LiveMark(14.dp)
                        Spacer(Modifier.size(5.dp))
                    }
                    Text(item.title, color = labelColor, fontSize = 14.sp, fontWeight = FontWeight.Medium)
                }
            }
        }
        model.uploadDevices?.let { devices ->
            UploadDeviceMenu(devices, model.deviceFilter, enabled = !selection.active, onSelect = model::selectDevice)
        }
        Box(Modifier.fillMaxWidth().weight(1f)) {
            key(model.filter, model.deviceFilter?.id) {
                if ((model.isLoading || model.isLoadingMore) && model.photos.isEmpty()) {
                    Column(Modifier.align(Alignment.Center), horizontalAlignment = Alignment.CenterHorizontally) {
                        CircularProgressIndicator(color = colors.live)
                        Text("正在同步", color = colors.muted, fontSize = 14.sp, modifier = Modifier.padding(top = 12.dp))
                    }
                } else {
                    RefreshableLibrary(model, onOpen = { opened = it })
                }
            }
        }
        if (selection.active) {
            SelectionActions(
                onDownload = {
                    if (selection.prepare(LibraryAction.Download, model.photos)) {
                        if (Access.needsWritePermission(context)) {
                            writePermission.launch(Manifest.permission.WRITE_EXTERNAL_STORAGE)
                        } else {
                            model.confirmSelection(LibraryAction.Download)
                        }
                    }
                },
                onDelete = { selection.prepare(LibraryAction.Delete, model.photos) },
            )
        } else if (model.uploads.isNotEmpty()) {
            UploadBar(model) { showUploads = true }
        }
    }

    opened?.let { photo ->
        key(photo.id) {
            Box(Modifier.fillMaxSize().zIndex(1f)) {
                PhotoDetailScreen(model, photo) { opened = null }
            }
        }
    }
    if (showSettings) SettingsScreen(model) { showSettings = false }
    if (showUploads) UploadQueueScreen(model) { showUploads = false }
    SelectionDialogs(model)
    if (showDenied) {
        AlertDialog(
            onDismissRequest = { showDenied = false },
            title = { Text("需要相册权限") },
            text = { Text("允许访问所有照片和视频后，可以浏览整个相册。也可以只授权部分项目。") },
            confirmButton = {
                TextButton(onClick = {
                    showDenied = false
                    permissionSettings.launch(librarySettingsIntent(context))
                }) { Text("去设置") }
            },
            dismissButton = { TextButton(onClick = { showDenied = false }) { Text("取消") } },
        )
    }

}

@Composable
private fun UploadDeviceMenu(
    devices: List<UploadDevice>,
    current: UploadDevice?,
    enabled: Boolean,
    onSelect: (UploadDevice?) -> Unit,
) {
    val colors = palette()
    var expanded by remember(enabled) { mutableStateOf(false) }
    Box(Modifier.fillMaxWidth().padding(start = 18.dp, end = 18.dp, bottom = 6.dp)) {
        Row(
            Modifier.fillMaxWidth()
                .alpha(if (enabled) 1f else 0.55f)
                .clip(RoundedCornerShape(12.dp))
                .background(colors.elevated)
                .clickable(enabled = enabled, role = Role.Button) { expanded = true }
                .heightIn(min = 48.dp)
                .padding(horizontal = 12.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Text("上传设备", color = colors.muted, fontSize = 14.sp)
            Text(
                current?.name ?: "全部设备",
                modifier = Modifier.weight(1f),
                color = colors.ink,
                fontSize = 14.sp,
                fontWeight = FontWeight.Medium,
                textAlign = TextAlign.End,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            Icon(Icons.Filled.KeyboardArrowDown, contentDescription = null, tint = colors.ink, modifier = Modifier.size(20.dp))
        }
        DropdownMenu(
            expanded = expanded,
            onDismissRequest = { expanded = false },
            modifier = Modifier.widthIn(min = 200.dp),
            containerColor = colors.bg,
        ) {
            (listOf<UploadDevice?>(null) + devices).forEach { device ->
                val checked = current?.id == device?.id
                DropdownMenuItem(
                    text = { Text(device?.name ?: "全部设备", color = colors.ink) },
                    modifier = Modifier.semantics { selected = checked },
                    trailingIcon = {
                        if (checked) Icon(Icons.Filled.Check, contentDescription = null, tint = colors.ink)
                    },
                    enabled = enabled,
                    onClick = {
                        expanded = false
                        if (!checked) onSelect(device)
                    },
                )
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun RefreshableLibrary(model: AppModel, onOpen: (CloudPhoto) -> Unit) {
    val colors = palette()
    val state = rememberPullToRefreshState()
    val messages = remember { SnackbarHostState() }
    val scope = rememberCoroutineScope()
    var refreshing by remember { mutableStateOf(false) }

    // 先让下拉控件进入刷新状态，再请求数据。即使局域网响应很快，也能正常触发收起动画。
    LaunchedEffect(refreshing) {
        if (!refreshing) return@LaunchedEffect
        messages.currentSnackbarData?.dismiss()
        val error = try {
            model.refresh()
        } finally {
            refreshing = false
        }
        if (error != null && model.photos.isNotEmpty()) {
            scope.launch {
                val result = messages.showSnackbar(error, actionLabel = "重试", duration = SnackbarDuration.Short)
                if (result == SnackbarResult.ActionPerformed) refreshing = true
            }
        }
    }

    PullToRefreshBox(
        isRefreshing = refreshing,
        onRefresh = { if (!model.selection.active) refreshing = true },
        state = state,
        modifier = Modifier.fillMaxSize(),
        indicator = {
            PullToRefreshDefaults.Indicator(
                state = state,
                isRefreshing = refreshing,
                modifier = Modifier.align(Alignment.TopCenter),
                containerColor = colors.bg,
                color = colors.live,
            )
        },
    ) {
        if (model.photos.isEmpty()) {
            EmptyLibrary(model, refreshing, onRetry = { refreshing = true })
        } else {
            LibraryGrid(model, model.sections, onOpen)
        }
        SnackbarHost(messages, Modifier.align(Alignment.BottomCenter))
    }
}

@Composable
private fun EmptyLibrary(model: AppModel, refreshing: Boolean, onRetry: () -> Unit) {
    val colors = palette()
    val error = model.libraryError
    val device = model.deviceFilter
    val title = when (model.filter) {
        LibraryFilter.All -> if (device == null) "相册还是空的" else "还没有照片或视频"
        LibraryFilter.Live -> "还没有实况图"
        LibraryFilter.Image -> "还没有照片"
        LibraryFilter.Video -> "还没有视频"
    }
    val message = when {
        device != null -> "当前只显示「${device.name}」上传的内容。"
        model.filter == LibraryFilter.All -> "从手机相册上传。实况图会保持可以按住播放。"
        model.filter == LibraryFilter.Live -> "上传时选一张动态照片，或一张带实况标记的照片。"
        else -> "这个分类里还没有内容。"
    }
    Column(
        Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(top = 72.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        LiveMark(54.dp)
        Spacer(Modifier.height(14.dp))
        Text(if (error == null) title else "未能加载相册", color = colors.ink, fontSize = 20.sp, fontWeight = FontWeight.SemiBold)
        Text(error ?: message, color = colors.muted, fontSize = 14.sp, textAlign = TextAlign.Center, modifier = Modifier.padding(horizontal = 36.dp, vertical = 8.dp))
        if (error != null) {
            TextButton(onClick = onRetry, enabled = !refreshing) { Text("重试") }
        } else if (device != null) {
            TextButton(onClick = { model.selectDevice(null) }, enabled = !model.selection.active) { Text("查看全部设备") }
        }
        model.banner?.let { banner ->
            Text(banner, color = colors.danger, fontSize = 13.sp, textAlign = TextAlign.Center, modifier = Modifier.padding(horizontal = 28.dp))
        }
    }
}

@Composable
private fun LibraryGrid(
    model: AppModel,
    sections: List<com.yunce.photo.model.PhotoSection>,
    onOpen: (CloudPhoto) -> Unit,
) {
    val colors = palette()
    val gridState = rememberLazyGridState()
    LaunchedEffect(gridState) {
        snapshotFlow {
            if (model.selection.running != null) return@snapshotFlow null
            val layout = gridState.layoutInfo
            val last = layout.visibleItemsInfo.lastOrNull()?.index ?: -1
            // 等网格重新排版再判断位置，避免分页游标刚更新就按旧位置多请求一页。
            if (last >= 0 && last >= layout.totalItemsCount - 12) layout.totalItemsCount else null
        }.collect { count ->
            if (count != null && model.libraryError == null) model.loadMore()
        }
    }
    BoxWithGrid { columns, gridModifier ->
        LazyVerticalGrid(
            columns = GridCells.Fixed(columns),
            state = gridState,
            modifier = gridModifier,
        ) {
            sections.forEach { section ->
                item(key = "day-${section.day}", span = { GridItemSpan(columns) }) {
                    Text(
                        section.title,
                        color = colors.ink,
                        fontSize = 14.sp,
                        fontWeight = FontWeight.SemiBold,
                        modifier = Modifier.padding(horizontal = 18.dp, vertical = 8.dp),
                    )
                }
                items(section.photos.size, key = { section.photos[it].id }) { index ->
                    val photo = section.photos[index]
                    PhotoCell(model, photo, onOpen)
                }
            }
            if (model.nextBefore != null) {
                item(key = "more", span = { GridItemSpan(columns) }) {
                    Box(Modifier.fillMaxWidth().height(56.dp), contentAlignment = Alignment.Center) {
                        if (model.isLoadingMore) {
                            CircularProgressIndicator(color = colors.live, modifier = Modifier.size(24.dp))
                        } else {
                            TextButton(onClick = model::loadMore) {
                                Text(if (model.libraryError == null) "加载更多" else "加载失败，点击重试", color = colors.live)
                            }
                        }
                    }
                }
            }
            model.banner?.let { banner ->
                item(key = "banner", span = { GridItemSpan(columns) }) {
                    Text(banner, color = colors.danger, fontSize = 13.sp, modifier = Modifier.padding(horizontal = 18.dp, vertical = 8.dp))
                }
            }
        }
    }
}

@Composable
private fun BoxWithGrid(content: @Composable (Int, Modifier) -> Unit) {
    androidx.compose.foundation.layout.BoxWithConstraints(Modifier.fillMaxSize()) {
        val columns = if (maxWidth.value.isFinite()) {
            (maxWidth / 108.dp).toInt().coerceIn(3, 12)
        } else {
            3
        }
        val gridModifier = if (maxHeight.value.isFinite()) {
            Modifier.fillMaxWidth().height(maxHeight)
        } else {
            Modifier.fillMaxSize()
        }
        content(columns, gridModifier)
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun PhotoCell(
    model: AppModel,
    photo: CloudPhoto,
    onOpen: (CloudPhoto) -> Unit,
) {
    val colors = palette()
    val selection = model.selection
    val checked = photo.id in selection
    LaunchedEffect(photo.id) { model.loadThumb(photo.id) }
    Box(
        Modifier
            .padding(1.dp)
            .aspectRatio(1f)
            .semantics { if (selection.active) selected = checked }
            .combinedClickable(
                enabled = !selection.locked,
                onClickLabel = if (selection.active) "切换选择" else "预览",
                onLongClickLabel = "多选",
                onClick = { if (selection.active) model.toggleSelection(photo) else onOpen(photo) },
                onLongClick = { model.toggleSelection(photo) },
            ),
    ) {
        val image = model.thumbnails.images[photo.id]
        if (image != null) {
            Image(image, contentDescription = null, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize())
        } else {
            Box(Modifier.fillMaxSize().background(colors.elevated))
        }
        if (photo.kind == PhotoKind.Live || photo.kind == PhotoKind.Video) {
            Box(
                Modifier
                    .align(Alignment.BottomStart)
                    .padding(6.dp)
                    .clip(RoundedCornerShape(6.dp))
                    .background(colors.bg.copy(alpha = 0.82f))
                    .padding(5.dp),
            ) {
                if (photo.kind == PhotoKind.Live) LiveMark(12.dp) else Icon(Icons.Filled.PlayArrow, null, tint = colors.ink, modifier = Modifier.size(12.dp))
            }
        }
        if (selection.active) SelectionOverlay(checked)
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun UploadBar(model: AppModel, onClick: () -> Unit) {
    val colors = palette()
    val running = model.runningJobs()
    val speed = uploadSpeed(model, running)
    val status = when {
        model.uploadsPaused -> "${model.waitingCount()} 项已暂停"
        running.size > 1 -> "同时上传 ${running.size} 项"
        running.isNotEmpty() -> {
            val active = running.first()
            "${model.displayTitle(active)} · ${active.phase}"
        }
        model.confirmingCount() > 0 -> "${model.confirmingCount()} 项正在确认"
        model.waitingCount() > 0 -> "${model.waitingCount()} 项等待上传"
        model.failedCount() > 0 -> "${model.failedCount()} 项失败"
        else -> "查看上传进度"
    }
    Row(
        Modifier
            .fillMaxWidth()
            .background(colors.bg)
            .combinedClickable(onClick = onClick)
            .padding(horizontal = 18.dp, vertical = 12.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Column(Modifier.weight(1f)) {
            Text("上传任务", color = colors.ink, fontSize = 14.sp, fontWeight = FontWeight.SemiBold)
            Text(status, color = colors.muted, fontSize = 12.sp, maxLines = 1)
        }
        if (speed != null) {
            Text(speed, color = colors.live, fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
        }
        Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, contentDescription = null, tint = colors.muted)
    }
}
