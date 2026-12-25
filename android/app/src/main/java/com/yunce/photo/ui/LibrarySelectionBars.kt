package com.yunce.photo.ui

import android.widget.Toast
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CenterAlignedTopAppBar
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.yunce.photo.model.AppModel
import com.yunce.photo.model.LibraryAction

@Composable
internal fun BoxScope.SelectionOverlay(selected: Boolean) {
    val colors = palette()
    if (selected) Box(Modifier.matchParentSize().background(Color.Black.copy(alpha = 0.32f)))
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
        if (selected) Icon(Icons.Filled.Check, contentDescription = null, tint = colors.onLive, modifier = Modifier.size(16.dp))
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun SelectionHeader(
    count: Int,
    allLoadedSelected: Boolean,
    hasMore: Boolean,
    onCancel: () -> Unit,
    onSelectAll: () -> Unit,
) {
    val colors = palette()
    val selectLabel = when {
        allLoadedSelected -> "取消全选"
        hasMore -> "全选已加载"
        else -> "全选"
    }
    CenterAlignedTopAppBar(
        modifier = Modifier.padding(vertical = 8.dp),
        title = {
            Text(
                "已选 $count 项",
                color = colors.ink,
                fontSize = 17.sp,
                fontWeight = FontWeight.SemiBold,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        },
        navigationIcon = {
            TextButton(onClick = onCancel) { Text("取消", color = colors.ink) }
        },
        actions = {
            TextButton(onClick = onSelectAll) { Text(selectLabel, color = colors.ink) }
        },
        windowInsets = WindowInsets(0, 0, 0, 0),
        colors = TopAppBarDefaults.centerAlignedTopAppBarColors(containerColor = colors.bg),
    )
}

@Composable
internal fun SelectionActions(onDownload: () -> Unit, onDelete: () -> Unit) {
    val colors = palette()
    Column(Modifier.fillMaxWidth().background(colors.bg)) {
        HorizontalDivider(color = colors.line)
        Row(Modifier.fillMaxWidth().padding(horizontal = 8.dp, vertical = 6.dp)) {
            TextButton(onClick = onDownload, modifier = Modifier.weight(1f)) {
                Icon(DownloadIcon, contentDescription = null, modifier = Modifier.size(22.dp), tint = colors.ink)
                Text("下载", color = colors.ink, fontSize = 16.sp, modifier = Modifier.padding(start = 6.dp))
            }
            TextButton(onClick = onDelete, modifier = Modifier.weight(1f)) {
                Icon(Icons.Filled.Delete, contentDescription = null, modifier = Modifier.size(22.dp), tint = colors.danger)
                Text("删除", color = colors.danger, fontSize = 16.sp, modifier = Modifier.padding(start = 6.dp))
            }
        }
    }
}

@Composable
internal fun SelectionDialogs(model: AppModel) {
    val selection = model.selection
    val context = LocalContext.current
    selection.pending?.takeIf { it.action == LibraryAction.Delete }?.let { batch ->
        AlertDialog(
            onDismissRequest = selection::dismissRequest,
            title = { Text("从云册删除这 ${batch.photos.size} 项？") },
            text = { Text("删除后无法恢复。手机相册里的原件会保留。") },
            confirmButton = {
                TextButton(onClick = { model.confirmSelection(LibraryAction.Delete) }) {
                    Text("删除 ${batch.photos.size} 项", color = MaterialTheme.colorScheme.error)
                }
            },
            dismissButton = { TextButton(onClick = selection::dismissRequest) { Text("取消") } },
        )
    }
    selection.running?.let { batch ->
        val total = batch.photos.size
        AlertDialog(
            onDismissRequest = {},
            title = { Text("正在${batch.action.title} ${minOf(selection.completed + 1, total)} / $total") },
            text = {
                Column {
                    LinearProgressIndicator(
                        progress = { (selection.completed + selection.fraction) / total },
                        modifier = Modifier.fillMaxWidth(),
                    )
                    if (selection.stopping) Text("处理完当前项后停止", modifier = Modifier.padding(top = 12.dp))
                }
            },
            confirmButton = {
                if (selection.completed + 1 < total) {
                    TextButton(enabled = !selection.stopping, onClick = selection::stopAfterCurrent) { Text("停止后续") }
                }
            },
        )
    }
    selection.result?.let { result ->
        val title = when (result.action) {
            LibraryAction.Download -> "已保存 ${result.succeeded} 项到手机相册"
            LibraryAction.Delete -> "已从云册删除 ${result.succeeded} 项"
        }
        val notes = buildList {
            if (result.separate > 0) add("${result.separate} 张实况图的照片和视频已分别保存。")
            if (result.failed > 0) add("${result.failed} 项失败。${result.error.orEmpty()}")
            if (result.skipped > 0) add("${result.skipped} 项未处理。")
            if (result.failed + result.skipped > 0) add("未完成的项目仍保持选中，可以重试。")
        }
        if (notes.isEmpty()) {
            LaunchedEffect(result) {
                Toast.makeText(context, title, Toast.LENGTH_SHORT).show()
                selection.dismissResult()
            }
        } else {
            AlertDialog(
                onDismissRequest = selection::dismissResult,
                title = { Text(title) },
                text = { Text(notes.joinToString("\n")) },
                confirmButton = { TextButton(onClick = selection::dismissResult) { Text("好") } },
            )
        }
    }
}
