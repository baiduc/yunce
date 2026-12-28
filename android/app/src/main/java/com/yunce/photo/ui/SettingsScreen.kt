package com.yunce.photo.ui

import android.content.pm.PackageManager
import android.os.Build
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.yunce.photo.media.Access
import com.yunce.photo.media.LibraryAccess
import com.yunce.photo.model.AppModel
import com.yunce.photo.model.UploadParallelism

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SettingsScreen(model: AppModel, onDismiss: () -> Unit) {
    val colors = palette()
    val context = LocalContext.current
    var cacheText by remember { mutableStateOf("正在计算") }
    var versionTick by remember { mutableIntStateOf(0) }
    val requestAccess = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        model.refreshLibraryAccess()
        if (model.libraryAccess != LibraryAccess.None) model.changePreloadLibrary(true)
    }
    LaunchedEffect(versionTick) {
        if (versionTick > 0) model.clearCache()
        cacheText = model.cacheSizeText()
    }
    val version = remember {
        val info = if (Build.VERSION.SDK_INT >= 33) {
            context.packageManager.getPackageInfo(context.packageName, PackageManager.PackageInfoFlags.of(0))
        } else {
            @Suppress("DEPRECATION")
            context.packageManager.getPackageInfo(context.packageName, 0)
        }
        info.versionName ?: "1.0"
    }
    ModalBottomSheet(onDismissRequest = onDismiss, containerColor = colors.bg) {
        Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(22.dp)) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Text("设置", color = colors.ink, fontSize = 20.sp, fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f))
                TextButton(onClick = onDismiss) { Text("完成", color = colors.ink) }
            }
            SectionTitle("电脑")
            SelectionContainer {
                Text(
                    if (model.serverURL.isEmpty()) "还没有连接" else model.serverURL,
                    color = colors.ink,
                    fontSize = 14.sp,
                )
            }
            Text(
                "换电脑或换了网络时，重新扫描页面上的二维码，或在连接页输入地址。",
                color = colors.muted,
                fontSize = 13.sp,
            )
            TextButton(onClick = {
                model.forgetServer()
                onDismiss()
            }) { Text("重新扫码", color = colors.ink) }

            SectionTitle("手机相册")
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("打开云册时预读相册", color = colors.ink, modifier = Modifier.weight(1f))
                Switch(checked = model.preloadLibrary, onCheckedChange = { enabled ->
                    if (enabled && model.libraryAccess == LibraryAccess.None) {
                        requestAccess.launch(Access.requestLibrary(context))
                    } else {
                        model.changePreloadLibrary(enabled)
                    }
                })
            }
            Text("提前读取照片和视频列表，点「＋」即可选择。只有点「上传」后才会发送到电脑。", color = colors.muted, fontSize = 13.sp)
            if (model.libraryAccess != LibraryAccess.Full) {
                TextButton(onClick = { context.startActivity(librarySettingsIntent(context)) }) {
                    Text(if (model.libraryAccess == LibraryAccess.None) "未授权，去设置允许访问" else "仅可访问部分项目，去设置管理权限", color = colors.ink)
                }
            }

            SectionTitle("上传")
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("最多同时上传 ${model.uploadConcurrency} 路", color = colors.ink, modifier = Modifier.weight(1f))
                TextButton(onClick = { model.changeUploadConcurrency(model.uploadConcurrency - 1) }, enabled = model.uploadConcurrency > 1) {
                    Text("－", color = colors.ink)
                }
                TextButton(onClick = { model.changeUploadConcurrency(model.uploadConcurrency + 1) }, enabled = model.uploadConcurrency < UploadParallelism.MAXIMUM) {
                    Text("＋", color = colors.ink)
                }
            }
            Text(
                "默认 ${UploadParallelism.DEFAULT} 路，最多 ${UploadParallelism.MAXIMUM} 路。正在确认的任务不占上传名额。传输反复停顿时会暂时减少路数，平稳后逐步恢复。",
                color = colors.muted,
                fontSize = 13.sp,
            )

            SectionTitle("本机缓存")
            Text(cacheText, color = colors.ink, fontSize = 14.sp)
            TextButton(onClick = {
                versionTick += 1
            }) { Text("清除缓存", color = colors.ink) }

            SectionTitle("实况图")
            Text(
                "上传时会原样带走静图和配套视频，不转成普通照片或普通视频。在云册里按住画面就能播放。保存到系统相册后，会写成动态照片，在相册里按住同样能播，声音也在。",
                color = colors.muted,
                fontSize = 14.sp,
            )
            Spacer(Modifier.height(8.dp))
            Text(
                "手机里的动态照片会拆成静图和配套视频再上传。来自 iPhone 的实况图在这里同样可以按住播放。",
                color = colors.muted,
                fontSize = 14.sp,
            )
            Spacer(Modifier.height(18.dp))
            Text("云册 $version", color = colors.muted, fontSize = 12.sp)
            Spacer(Modifier.height(24.dp))
        }
    }
}

@Composable
private fun SectionTitle(title: String) {
    Text(
        title,
        color = palette().live,
        fontSize = 12.sp,
        fontWeight = FontWeight.SemiBold,
        modifier = Modifier.padding(top = 22.dp, bottom = 8.dp),
    )
}
