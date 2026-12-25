package com.yunce.photo.media

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.content.ContextCompat

enum class LibraryAccess { None, Limited, Full }

object Access {
    fun library(context: Context): LibraryAccess {
        if (Build.VERSION.SDK_INT < 33) {
            return if (granted(context, Manifest.permission.READ_EXTERNAL_STORAGE)) LibraryAccess.Full else LibraryAccess.None
        }
        return library(
            images = granted(context, Manifest.permission.READ_MEDIA_IMAGES),
            videos = granted(context, Manifest.permission.READ_MEDIA_VIDEO),
            selected = Build.VERSION.SDK_INT >= 34 && granted(context, Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED),
        )
    }

    internal fun library(images: Boolean, videos: Boolean, selected: Boolean) = when {
        images && videos -> LibraryAccess.Full
        images || videos || selected -> LibraryAccess.Limited
        else -> LibraryAccess.None
    }

    fun needsWritePermission(context: Context): Boolean {
        return Build.VERSION.SDK_INT <= 28 &&
            !granted(context, Manifest.permission.WRITE_EXTERNAL_STORAGE)
    }

    fun requestLibrary(context: Context, includeNotifications: Boolean = false): Array<String> {
        val wanted = mutableListOf<String>()
        if (Build.VERSION.SDK_INT >= 33) {
            wanted += Manifest.permission.READ_MEDIA_IMAGES
            wanted += Manifest.permission.READ_MEDIA_VIDEO
            if (Build.VERSION.SDK_INT >= 34) wanted += Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED
            if (includeNotifications) wanted += Manifest.permission.POST_NOTIFICATIONS
        } else {
            wanted += Manifest.permission.READ_EXTERNAL_STORAGE
        }
        return wanted.filter { !granted(context, it) }.toTypedArray()
    }

    private fun granted(context: Context, permission: String): Boolean {
        return ContextCompat.checkSelfPermission(context, permission) == PackageManager.PERMISSION_GRANTED
    }
}
