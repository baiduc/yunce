package com.yunce.photo.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.yunce.photo.model.AppModel
import com.yunce.photo.model.UploadJob
import com.yunce.photo.model.YunCeFormat

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun UploadQueueScreen(model: AppModel, onDismiss: () -> Unit) {
    val colors = palette()
    var confirmCancel by remember { mutableStateOf(false) }
    if (confirmCancel) {
        AlertDialog(
            onDismissRequest = { confirmCancel = false },
            title = { Text("取消已暂停的任务？") },
            text = { Text("将从队列移除 ${model.waitingCount()} 项待传任务，重新上传时可能需要从头开始。手机上的原文件不会被删除。") },
            confirmButton = {
                TextButton(onClick = {
                    confirmCancel = false
                    model.cancelQueued()
                }) { Text("取消待传", color = colors.danger) }
            },
            dismissButton = {
                TextButton(onClick = { confirmCancel = false }) { Text("保留任务") }
            },
        )
    }
    ModalBottomSheet(onDismissRequest = onDismiss, containerColor = colors.bg) {
        Row(
            Modifier.fillMaxWidth().padding(horizontal = 14.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            if (model.uploads.size > model.failedCount()) {
                TextButton(onClick = {
                    if (model.uploadsPaused) model.resumeUploads() else model.pauseUploads()
                }) {
                    Text(if (model.uploadsPaused) "全部继续" else "全部暂停", color = colors.live)
                }
            }
            if (model.waitingCount() > 0) {
                TextButton(onClick = {
                    if (model.uploadsPaused) confirmCancel = true else model.cancelQueued()
                }) {
                    Text(if (model.uploadsPaused) "取消待传" else "取消等待", color = colors.ink)
                }
            }
            Spacer(Modifier.weight(1f))
            TextButton(onClick = onDismiss) { Text("完成", color = colors.ink) }
        }
        LazyColumn(Modifier.fillMaxSize().padding(horizontal = 22.dp)) {
            item {
                Text("上传", color = colors.ink, fontSize = 20.sp, fontWeight = FontWeight.SemiBold)
                Spacer(Modifier.height(12.dp))
                Summary(model)
                Spacer(Modifier.height(22.dp))
                Text("任务", color = colors.live, fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
                Spacer(Modifier.height(8.dp))
                if (model.uploads.isEmpty()) {
                    Text("从相册选好的照片会出现在这里。", color = colors.muted, fontSize = 14.sp)
                }
            }
            items(model.uploads, key = { it.id }) { job -> TaskRow(model, job) }
            item(key = "upload-logs") {
                Spacer(Modifier.height(22.dp))
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text("日志", color = colors.live, fontSize = 12.sp, fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f))
                    if (model.logs.isNotEmpty()) {
                        TextButton(onClick = { model.submitLogs() }, enabled = !model.submittingLogs) {
                            Text(if (model.submittingLogs) "提交中" else "提交", color = colors.ink)
                        }
                        TextButton(onClick = { model.clearLogs() }) { Text("清空", color = colors.muted) }
                    }
                }
                UploadLogs(model)
                Spacer(Modifier.height(24.dp))
            }
        }
    }
}

@Composable
private fun UploadLogs(model: AppModel) {
    val colors = palette()
    val lines = model.logs.toList()
    if (lines.isEmpty()) {
        Text("上传时的步骤会记在这里。", color = colors.muted, fontSize = 12.sp)
        return
    }
    val state = rememberLazyListState(initialFirstVisibleItemIndex = lines.lastIndex)
    // 达到日志上限后行数不变，仍需跟随最新一条。
    LaunchedEffect(lines.last().id) { state.scrollToItem(lines.lastIndex) }
    LazyColumn(
        state = state,
        modifier = Modifier.fillMaxWidth().heightIn(max = 240.dp).background(colors.bg),
    ) {
        items(lines, key = { it.id }) { line ->
            Text(
                remember(line) { "${YunCeFormat.clock(line.time)}  ${line.message}" },
                color = colors.ink.copy(alpha = 0.9f),
                fontSize = 12.sp,
                fontFamily = FontFamily.Monospace,
                modifier = Modifier.padding(vertical = 2.dp),
            )
        }
    }
}

@Composable
private fun Summary(model: AppModel) {
    val colors = palette()
    val active = model.activeJob()
    val failed = model.failedCount()
    val confirming = model.confirmingCount()
    when {
        model.uploadsPaused -> {
            Text("${model.waitingCount()} 项已暂停", color = colors.ink, fontSize = 20.sp, fontWeight = FontWeight.SemiBold)
            Text("全部继续后将核对断点，只上传剩余部分。", color = colors.muted, fontSize = 13.sp)
        }
        model.runningCount() > 1 -> {
            val running = model.runningJobs()
            val fallback = if (running.any { it.phase == "正在上传" }) "正在上传" else "正在读取原文件"
            Text("同时上传 ${model.runningCount()} 项", color = colors.ink, fontSize = 20.sp, fontWeight = FontWeight.SemiBold)
            Text(uploadSpeed(model, running) ?: fallback, color = colors.live, fontSize = 28.sp, fontWeight = FontWeight.SemiBold)
            Text("每项的速度和进度在下面。", color = colors.muted, fontSize = 13.sp)
        }
        active != null -> {
            val pace = model.pace(active.id)
            Text(model.displayTitle(active), color = colors.ink, fontSize = 20.sp, fontWeight = FontWeight.SemiBold, maxLines = 1)
            Text(
                pace.speedText.ifEmpty { active.phase },
                color = colors.live,
                fontSize = 28.sp,
                fontWeight = FontWeight.SemiBold,
            )
            Text(detail(active, pace), color = colors.muted, fontSize = 13.sp)
            LinearProgressIndicator(
                progress = { pace.progress.toFloat() },
                color = colors.live,
                trackColor = colors.elevated,
                modifier = Modifier.fillMaxWidth().padding(top = 8.dp),
            )
        }
        confirming > 0 -> Text("$confirming 项正在确认", color = colors.ink, fontSize = 20.sp, fontWeight = FontWeight.SemiBold)
        model.waitingCount() > 0 -> {
            Text("没有正在上传的任务", color = colors.ink, fontSize = 20.sp, fontWeight = FontWeight.SemiBold)
            Text("还有 ${model.waitingCount()} 项在等待。", color = colors.muted, fontSize = 13.sp)
            TextButton(onClick = { model.resumeUploads() }) { Text("继续上传", color = colors.live) }
        }
        failed > 0 -> Text("$failed 项失败", color = colors.ink, fontSize = 20.sp, fontWeight = FontWeight.SemiBold)
        else -> Text("没有上传任务", color = colors.ink, fontSize = 20.sp, fontWeight = FontWeight.SemiBold)
    }
    Text(
        if (model.uploadsPaused) "${model.uploads.size} 项 · 已暂停 ${model.waitingCount()} · 失败 $failed"
        else "${model.uploads.size} 项 · 上传 ${model.runningCount()} · 确认 $confirming · 等待 ${model.waitingCount()} · 失败 $failed",
        color = colors.muted,
        fontSize = 12.sp,
        modifier = Modifier.padding(top = 8.dp),
    )
}

@Composable
private fun TaskRow(model: AppModel, job: UploadJob) {
    val colors = palette()
    androidx.compose.runtime.LaunchedEffect(job.id) { model.resolveTitle(job) }
    val running = model.isRunning(job.id)
    val pace = model.pace(job.id)
    Column(Modifier.fillMaxWidth().padding(vertical = 8.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text(model.displayTitle(job), color = colors.ink, fontSize = 14.sp, fontWeight = FontWeight.Medium, modifier = Modifier.weight(1f), maxLines = 1)
            when {
                job.error != null -> TextButton(onClick = { model.retry(job) }) {
                    Text(if (model.uploadsPaused) "加入队列" else "重试", color = colors.live)
                }
                running && pace.speedText.isNotEmpty() -> Text(pace.speedText, color = colors.live, fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
                else -> Text("${(pace.progress * 100).toInt()}%", color = colors.muted, fontSize = 12.sp)
            }
            IconButton(onClick = { model.cancelJob(job.id) }) {
                Icon(Icons.Filled.Close, contentDescription = if (running) "跳过并上传下一项" else "取消", tint = colors.muted)
            }
        }
        Text(job.error ?: detail(job, pace, model.uploadsPaused), color = if (job.error == null) colors.muted else colors.danger, fontSize = 12.sp, maxLines = 2)
        LinearProgressIndicator(
            progress = { pace.progress.toFloat() },
            color = if (job.error == null) colors.live else colors.danger,
            trackColor = colors.elevated,
            modifier = Modifier.fillMaxWidth().padding(top = 6.dp),
        )
    }
}

// 速度每秒更新一次，总览和多任务摘要无需跟随每个字节进度回调重组。
@Composable
internal fun uploadSpeed(model: AppModel, running: List<UploadJob>): String? {
    if (running.isEmpty()) return null
    val rate by remember(model, running) {
        derivedStateOf {
            val total = running.sumOf { model.pace(it.id).speedBytes }
            total.takeIf {
                total > 1 || running.any { job -> job.phase == "正在上传" && model.pace(job.id).speedText.isNotEmpty() }
            }
        }
    }
    return remember(rate) { rate?.let(YunCeFormat::speed) }
}

private fun detail(job: UploadJob, pace: com.yunce.photo.model.UploadPace, paused: Boolean = false): String {
    val phase = if (paused) "已暂停" else job.phase
    if (pace.bytesExpected > 0) {
        val sent = YunCeFormat.fileSize(pace.bytesSent)
        val total = YunCeFormat.fileSize(pace.bytesExpected)
        return "$phase · $sent / $total"
    }
    return phase
}
