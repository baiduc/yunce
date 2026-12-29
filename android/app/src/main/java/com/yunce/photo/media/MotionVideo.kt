package com.yunce.photo.media

import android.content.Context
import android.net.Uri
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.transformer.Composition
import androidx.media3.transformer.ExportException
import androidx.media3.transformer.ExportResult
import androidx.media3.transformer.Transformer
import com.yunce.photo.model.ArchiveException
import java.io.File
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** MOV 可能带有 LPCM 音轨，不能直接交给 MP4 封装器。兼容的视频轨由 Media3 直接复制。 */
internal suspend fun convertMotionVideo(context: Context, source: File, output: File) {
    // Transformer 的启动、回调和取消使用同一个 Looper，实际转码由它的工作线程完成。
    withContext(Dispatchers.Main.immediate) {
        val result = CompletableDeferred<ExportResult>()
        val transformer = Transformer.Builder(context)
            .setAudioMimeType(MimeTypes.AUDIO_AAC)
            .addListener(object : Transformer.Listener {
                override fun onCompleted(composition: Composition, exportResult: ExportResult) {
                    result.complete(exportResult)
                }

                override fun onError(composition: Composition, exportResult: ExportResult, exportException: ExportException) {
                    result.completeExceptionally(exportException)
                }
            })
            .build()
        try {
            transformer.start(MediaItem.fromUri(Uri.fromFile(source)), output.absolutePath)
            if (result.await().videoFrameCount <= 0) {
                throw ArchiveException("配套视频没有可用画面，未写入相册。")
            }
        } catch (cancelled: CancellationException) {
            transformer.cancel()
            throw cancelled
        } catch (error: ExportException) {
            throw ArchiveException("实况视频转换失败（${error.errorCode}），未写入相册。").apply { initCause(error) }
        }
    }
}
