package com.yunce.photo.media

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.content.ContextCompat

object Access {
    fun isLimited(context: Context): Boolean {
        return when {
            Build.VERSION.SDK_INT >= 34 -> {
                val images = granted(context, Manifest.permission.READ_MEDIA_IMAGES)
                val videos = granted(context, Manifest.permission.READ_MEDIA_VIDEO)
                val partial = granted(context, Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED)
                (partial || !images || !videos) && !(images && videos)
            }
            Build.VERSION.SDK_INT >= 33 -> {
                !granted(context, Manifest.permission.READ_MEDIA_IMAGES) ||
                    !granted(context, Manifest.permission.READ_MEDIA_VIDEO)
            }
            else -> !granted(context, Manifest.permission.READ_EXTERNAL_STORAGE)
        }
    }

    fun hasFullLibrary(context: Context): Boolean {
        return when {
            Build.VERSION.SDK_INT >= 33 -> {
                granted(context, Manifest.permission.READ_MEDIA_IMAGES) &&
                    granted(context, Manifest.permission.READ_MEDIA_VIDEO)
            }
            else -> granted(context, Manifest.permission.READ_EXTERNAL_STORAGE)
        }
    }

    fun canRead(context: Context): Boolean {
        return when {
            Build.VERSION.SDK_INT >= 34 -> {
                val images = granted(context, Manifest.permission.READ_MEDIA_IMAGES)
                val videos = granted(context, Manifest.permission.READ_MEDIA_VIDEO)
                val partial = granted(context, Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED)
                (images && videos) || partial
            }
            Build.VERSION.SDK_INT >= 33 -> {
                granted(context, Manifest.permission.READ_MEDIA_IMAGES) &&
                    granted(context, Manifest.permission.READ_MEDIA_VIDEO)
            }
            else -> granted(context, Manifest.permission.READ_EXTERNAL_STORAGE)
        }
    }

    fun needsWritePermission(context: Context): Boolean {
        return Build.VERSION.SDK_INT <= 28 &&
            !granted(context, Manifest.permission.WRITE_EXTERNAL_STORAGE)
    }

    fun requestForUpload(context: Context): Array<String> {
        val wanted = mutableListOf<String>()
        if (Build.VERSION.SDK_INT >= 33) {
            wanted += Manifest.permission.READ_MEDIA_IMAGES
            wanted += Manifest.permission.READ_MEDIA_VIDEO
            if (Build.VERSION.SDK_INT >= 34) wanted += Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED
            wanted += Manifest.permission.POST_NOTIFICATIONS
        } else {
            wanted += Manifest.permission.READ_EXTERNAL_STORAGE
        }
        return wanted.filter { !granted(context, it) }.toTypedArray()
    }

    private fun granted(context: Context, permission: String): Boolean {
        return ContextCompat.checkSelfPermission(context, permission) == PackageManager.PERMISSION_GRANTED
    }
}
