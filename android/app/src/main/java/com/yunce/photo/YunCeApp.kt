package com.yunce.photo

import android.app.Application
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.ProcessLifecycleOwner
import com.yunce.photo.model.AppModel
import org.osmdroid.config.Configuration
import java.io.File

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
    override fun onBind(intent: Intent?) = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val notification = Notifications.build(this)
        if (Build.VERSION.SDK_INT >= 29) {
            startForeground(Notifications.ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        } else {
            startForeground(Notifications.ID, notification)
        }
        return START_NOT_STICKY
    }
}
