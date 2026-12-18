package com.yunce.photo.ui

import android.content.ContentUris
import android.content.Context
import android.graphics.Bitmap
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import android.util.Size
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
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
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import kotlinx.coroutines.launch
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

private data class DeviceMedia(val uri: Uri, val video: Boolean)

@Composable
fun DeviceLibraryScreen(onCancel: () -> Unit, onUpload: (List<String>) -> Unit) {
    val colors = palette()
    val context = LocalContext.current
    var items by remember { mutableStateOf<List<DeviceMedia>?>(null) }
    val selection = remember { androidx.compose.runtime.mutableStateMapOf<Uri, Boolean>() }
    var inverted by remember { mutableStateOf(false) }
    var preparing by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    BackHandler(onBack = onCancel)
    LaunchedEffect(Unit) {
        items = withContext(Dispatchers.IO) { loadDeviceMedia(context) }
    }
    val media = items.orEmpty()
    val count = if (inverted) media.size - selection.size else selection.size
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
                    "全部照片",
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
        Box(Modifier.weight(1f).fillMaxWidth()) {
            when (val loaded = items) {
                null -> {
                    Column(Modifier.fillMaxSize(), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.Center) {
                        CircularProgressIndicator(color = colors.live)
                        Text("正在读取", color = colors.muted, fontSize = 14.sp, modifier = Modifier.padding(top = 12.dp))
                    }
                }
                emptyList<DeviceMedia>() -> {
                    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                        Text("相册里没有照片或视频", color = colors.muted, fontSize = 15.sp)
                    }
                }
                else -> {
                    LazyVerticalGrid(
                        columns = GridCells.Adaptive(108.dp),
                        modifier = Modifier.fillMaxSize(),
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
                            onUpload(ids)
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
    var bitmap by remember(item.uri) { mutableStateOf<Bitmap?>(null) }
    LaunchedEffect(item.uri) {
        bitmap = withContext(Dispatchers.IO) {
            runCatching { loadDeviceThumb(context, item) }.getOrNull()
        }
    }
    Box(
        Modifier
            .aspectRatio(1f)
            .background(colors.elevated)
            .clickable(onClick = onClick),
    ) {
        val image = bitmap
        if (image != null) {
            Image(image.asImageBitmap(), contentDescription = null, modifier = Modifier.fillMaxSize(), contentScale = ContentScale.Crop)
        }
        if (selected) {
            Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.32f)))
        }
        if (item.video) {
            Icon(
                Icons.Filled.PlayArrow,
                contentDescription = null,
                tint = colors.ink,
                modifier = Modifier
                    .align(Alignment.BottomStart)
                    .padding(6.dp)
                    .clip(RoundedCornerShape(6.dp))
                    .background(colors.bg.copy(alpha = 0.82f))
                    .padding(5.dp)
                    .size(12.dp),
            )
        }
        Box(
            Modifier
                .align(Alignment.TopEnd)
                .padding(6.dp)
                .size(24.dp)
                .clip(CircleShape)
                .background(if (selected) colors.ink else Color.White.copy(alpha = 0.92f))
                .border(1.5.dp, if (selected) colors.ink else Color.Black.copy(alpha = 0.45f), CircleShape),
            contentAlignment = Alignment.Center,
        ) {
            if (selected) {
                Icon(Icons.Filled.Check, contentDescription = null, tint = colors.onLive, modifier = Modifier.size(16.dp))
            }
        }
    }
}

private fun loadDeviceMedia(context: Context): List<DeviceMedia> {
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
    val sort = "${MediaStore.Files.FileColumns.DATE_ADDED} DESC"
    val found = mutableListOf<DeviceMedia>()
    context.contentResolver.query(uri, projection, selection, args, sort)?.use { cursor ->
        val idColumn = cursor.getColumnIndexOrThrow(MediaStore.Files.FileColumns._ID)
        val typeColumn = cursor.getColumnIndexOrThrow(MediaStore.Files.FileColumns.MEDIA_TYPE)
        while (cursor.moveToNext()) {
            val id = cursor.getLong(idColumn)
            val video = cursor.getInt(typeColumn) == MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO
            val collection = if (video) {
                MediaStore.Video.Media.EXTERNAL_CONTENT_URI
            } else {
                MediaStore.Images.Media.EXTERNAL_CONTENT_URI
            }
            found += DeviceMedia(ContentUris.withAppendedId(collection, id), video)
        }
    }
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
