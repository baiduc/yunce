package com.yunce.photo

import android.app.Application
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.PowerManager
import androidx.core.app.NotificationCompat
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.ProcessLifecycleOwner
import com.yunce.photo.model.AppModel
import org.osmdroid.config.Configuration
import java.io.File
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

class YunCeApp : Application() {
    lateinit var model: AppModel
        private set

    override fun onCreate() {
        super.onCreate()
        val maps = Configuration.getInstance()
        maps.userAgentValue = packageName
        maps.osmdroidBasePath = File(cacheDir, "osmdroid")
        maps.osmdroidTileCache = File(cacheDir, "osmdroid/tiles")
        maps.osmdroidBasePath.mkdirs()
        maps.osmdroidTileCache.mkdirs()
        Notifications.createChannel(this)
        model = AppModel(this)
        ProcessLifecycleOwner.get().lifecycle.addObserver(object : DefaultLifecycleObserver {
            override fun onStop(owner: LifecycleOwner) {
                model.noteBackground()
            }

            override fun onStart(owner: LifecycleOwner) {
                model.noteForeground()
            }
        })
    }
}

object Notifications {
    const val CHANNEL = "yunce.uploads"
    const val ID = 7

    fun createChannel(app: Application) {
        if (Build.VERSION.SDK_INT < 26) return
        val channel = NotificationChannel(CHANNEL, "上传", NotificationManager.IMPORTANCE_LOW)
        channel.description = "照片上传到电脑时显示"
        app.getSystemService(NotificationManager::class.java).createNotificationChannel(channel)
    }

    fun build(service: android.content.Context): android.app.Notification {
        val open = PendingIntent.getActivity(
            service,
            0,
            Intent(service, MainActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        return NotificationCompat.Builder(service, CHANNEL)
            .setSmallIcon(R.drawable.ic_stat)
            .setContentTitle("云册")
            .setContentText("正在上传")
            .setOngoing(true)
            .setContentIntent(open)
            .build()
    }
}

class UploadService : android.app.Service() {
    private val scope = MainScope()
    private val model get() = (application as YunCeApp).model

    override fun onBind(intent: Intent?) = null

    override fun onCreate() {
        super.onCreate()
        val notification = Notifications.build(this)
        try {
            if (Build.VERSION.SDK_INT >= 29) {
                startForeground(Notifications.ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
            } else {
                startForeground(Notifications.ID, notification)
            }
        } catch (_: RuntimeException) {
            model.serviceUnavailable()
            stopSelf()
            return
        }

        // 不点亮屏幕。断网退避、队列清空或服务退出时立即释放。
        val lock = getSystemService(PowerManager::class.java)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "com.yunce.photo:UploadService")
        lock.setReferenceCounted(false)
        scope.launch {
            model.uploadWorkActive.collectLatest { active ->
                if (!active) return@collectLatest
                try {
                    while (isActive) {
                        lock.acquire(10 * 60_000L)
                        delay(9 * 60_000L)
                    }
                } finally {
                    if (lock.isHeld) lock.release()
                }
            }
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int) = START_NOT_STICKY

    override fun onTimeout(startId: Int, fgsType: Int) {
        model.serviceTimeout()
        stopSelf()
    }

    override fun onDestroy() {
        scope.cancel()
        super.onDestroy()
    }
}
