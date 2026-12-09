package com.yunce.photo.ui

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.provider.Settings
import android.util.Size
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.Preview
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.google.mlkit.vision.barcode.BarcodeScanning
import com.google.mlkit.vision.barcode.common.Barcode
import com.google.mlkit.vision.common.InputImage
import com.yunce.photo.model.AppModel
import com.yunce.photo.model.ServerUrl
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

@Composable
fun ConnectScreen(model: AppModel) {
    val colors = palette()
    val context = LocalContext.current
    var address by remember { mutableStateOf("") }
    var error by remember { mutableStateOf<String?>(null) }
    var scanning by remember { mutableStateOf(false) }
    var cameraDenied by remember { mutableStateOf(false) }
    var pendingCode by remember { mutableStateOf<String?>(null) }
    val permission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        cameraDenied = !granted
        if (granted) scanning = true
    }

    LaunchedEffect(pendingCode) {
        val code = pendingCode ?: return@LaunchedEffect
        pendingCode = null
        error = model.connect(code)
    }

    if (scanning) {
        ScanCover(
            onCode = { code ->
                scanning = false
                pendingCode = code
            },
            onClose = {
                scanning = false
                error = null
            },
        )
        return
    }

    Column(
        modifier = Modifier.fillMaxSize().safeDrawingPadding().padding(horizontal = 22.dp),
    ) {
        Spacer(Modifier.weight(1f))
        Text(
            "云册",
            color = colors.ink,
            fontSize = 34.sp,
            fontWeight = FontWeight.SemiBold,
            fontFamily = FontFamily.Serif,
            modifier = Modifier.padding(horizontal = 6.dp),
        )
        Spacer(Modifier.height(12.dp))
        Text(
            "可以扫电脑浏览器里云册页面上的二维码，也可以输入页面上列出的地址。电脑有多个地址时，手机会逐个试，连上能用的那个。",
            color = colors.muted,
            fontSize = 14.sp,
            modifier = Modifier.padding(horizontal = 6.dp),
        )
        Spacer(Modifier.weight(1f))
        val linking = model.linking
        if (linking != null) {
            CircularProgressIndicator(color = colors.live, modifier = Modifier.size(28.dp))
            Spacer(Modifier.height(8.dp))
            Text("正在尝试", color = colors.live, fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
            Text(linking, color = colors.ink, fontSize = 14.sp)
        } else {
            if (error != null) {
                Text(error!!, color = colors.danger, fontSize = 14.sp)
                Spacer(Modifier.height(12.dp))
            }
            YunCeField(
                value = address,
                onValueChange = { address = it },
                placeholder = "192.168.1.8:8787",
                onSubmit = {
                    val text = address.trim()
                    if (text.isNotEmpty() && model.linking == null) pendingCode = text
                },
            )
            Spacer(Modifier.height(14.dp))
            LiveButton(
                text = "连接",
                enabled = address.isNotBlank(),
                onClick = {
                    val text = address.trim()
                    if (text.isNotEmpty() && model.linking == null) pendingCode = text
                },
            )
            Spacer(Modifier.height(14.dp))
            if (cameraDenied) {
                Text("需要相机权限才能扫二维码。", color = colors.ink, fontSize = 14.sp)
                Spacer(Modifier.height(8.dp))
                LiveButton(text = "去设置打开相机", onClick = {
                    val intent = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                        data = Uri.fromParts("package", context.packageName, null)
                    }
                    context.startActivity(intent)
                })
            } else {
                LiveButton(text = if (error == null) "扫码" else "重新扫码", onClick = {
                    when (ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA)) {
                        PackageManager.PERMISSION_GRANTED -> scanning = true
                        else -> permission.launch(Manifest.permission.CAMERA)
                    }
                })
            }
        }
        Spacer(Modifier.height(28.dp))
    }
}

@Composable
private fun ScanCover(onCode: (String) -> Unit, onClose: () -> Unit) {
    val colors = palette()
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val delivered = remember { AtomicBoolean(false) }
    val pending = remember { AtomicReference<String?>(null) }
    val executor = remember { Executors.newSingleThreadExecutor() }
    val main = remember { ContextCompat.getMainExecutor(context) }
    val scanner = remember {
        BarcodeScanning.getClient(
            com.google.mlkit.vision.barcode.BarcodeScannerOptions.Builder()
                .setBarcodeFormats(Barcode.FORMAT_QR_CODE)
                .build(),
        )
    }

    DisposableEffect(Unit) {
        onDispose {
            scanner.close()
            executor.shutdown()
        }
    }

    Box(Modifier.fillMaxSize().background(androidx.compose.ui.graphics.Color.Black)) {
        AndroidView(
            factory = { viewContext ->
                val previewView = PreviewView(viewContext)
                val cameraProviderFuture = ProcessCameraProvider.getInstance(viewContext)
                cameraProviderFuture.addListener({
                    val cameraProvider = cameraProviderFuture.get()
                    val preview = Preview.Builder().build().also {
                        it.setSurfaceProvider(previewView.surfaceProvider)
                    }
                    val analysis = ImageAnalysis.Builder()
                        .setTargetResolution(Size(1280, 720))
                        .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                        .build()
                    analysis.setAnalyzer(executor) { imageProxy ->
                        val media = imageProxy.image
                        if (media == null || delivered.get()) {
                            imageProxy.close()
                            return@setAnalyzer
                        }
                        val image = InputImage.fromMediaImage(media, imageProxy.imageInfo.rotationDegrees)
                        scanner.process(image)
                            .addOnSuccessListener { codes ->
                                val raw = codes.firstOrNull()?.rawValue ?: return@addOnSuccessListener
                                if (raw.isEmpty() || ServerUrl.candidates(raw).isEmpty() || delivered.get()) return@addOnSuccessListener
                                val previous = pending.getAndSet(raw)
                                if (previous == raw) {
                                    if (delivered.compareAndSet(false, true)) {
                                        main.execute { onCode(raw) }
                                    }
                                } else {
                                    main.execute {
                                        previewView.postDelayed({
                                            if (!delivered.get() && pending.get() == raw) {
                                                if (delivered.compareAndSet(false, true)) onCode(raw)
                                            }
                                        }, 400)
                                    }
                                }
                            }
                            .addOnCompleteListener { imageProxy.close() }
                    }
                    try {
                        cameraProvider.unbindAll()
                        cameraProvider.bindToLifecycle(
                            lifecycleOwner,
                            CameraSelector.DEFAULT_BACK_CAMERA,
                            preview,
                            analysis,
                        )
                    } catch (_: Exception) {
                    }
                }, main)
                previewView
            },
            modifier = Modifier.fillMaxSize(),
        )
        Column(Modifier.fillMaxSize().safeDrawingPadding()) {
            Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 12.dp)) {
                IconButton(onClick = onClose) {
                    Box(
                        Modifier.size(36.dp).clip(CircleShape).background(colors.bg.copy(alpha = 0.72f)),
                        contentAlignment = Alignment.Center,
                    ) {
                        Icon(Icons.Filled.Close, contentDescription = "关闭", tint = colors.ink)
                    }
                }
            }
            Spacer(Modifier.weight(1f))
            Text(
                "把二维码放进画面里",
                color = colors.ink,
                fontSize = 14.sp,
                modifier = Modifier
                    .fillMaxWidth()
                    .background(colors.bg.copy(alpha = 0.94f))
                    .padding(22.dp),
            )
        }
    }
}
