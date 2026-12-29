package com.yunce.photo.model

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class UploadDeviceTest {
    private val phone = UploadDevice("device-a", "HUAWEI 15 Pro")
    private val iphone = UploadDevice("device-b", "iPhone 11")
    private val unknown = UploadDevice("unknown", "未知设备")

    @Test
    fun usesReadableModelWithoutRepeatingTheBrandOrAppendingAnIdentifier() {
        assertEquals("HUAWEI 15 Pro", UploadDevice.android("id-a", "HUAWEI", "ABC-AL00", "HUAWEI 15 Pro").name)
        assertEquals("HUAWEI Mate 70 Pro", UploadDevice.android("id-b", "Huawei", "ABC-AL00", "HUAWEI Mate 70 Pro").name)
        assertEquals("vivo 19", UploadDevice.android("id-c", "vivo", "vivo 19").name)
        assertEquals("vivo X100 Pro", UploadDevice.android("id-d", "vivo", "X100 Pro").name)
    }

    @Test
    fun personalOrUnrelatedSystemNamesAreIgnored() {
        for (name in listOf("小王的手机", "vivo 19", "HUAWEI 15 Pro 小王", "HUAWEI 13800138000")) {
            assertEquals("HUAWEI ABC-AL00", UploadDevice.android("id", "HUAWEI", "ABC-AL00", name).name)
        }
        assertEquals("Android", UploadDevice.android("id", "unknown", "unknown").name)
    }

    @Test
    fun filtersByStableIDAcrossRenamesAndRepeatedUploads() {
        val sources = listOf(phone, iphone)
        assertTrue(sources.includesDevice(null))
        assertTrue(sources.includesDevice(phone.copy(name = "新名称")))
        assertTrue(sources.includesDevice(iphone))
        assertFalse(sources.includesDevice(unknown))
        assertFalse(sources.includesDevice(iphone.copy(id = "device-c")))
    }

    @Test
    fun oldPhotosAreUnknownUntilADeviceIsAssociated() {
        val old = emptyList<UploadDevice>()
        assertTrue(old.includesDevice(null))
        assertTrue(old.includesDevice(unknown))
        assertFalse(old.includesDevice(iphone))
        assertFalse(old.withDevices(listOf(iphone)).includesDevice(unknown))
    }

    @Test
    fun aPhotoUpdatesTheMenuWithoutDroppingOtherDevices() {
        val updated = phone.copy(name = "Mate 70")
        val menu = listOf(phone, unknown).withDevices(listOf(iphone, updated))
        assertEquals(listOf(updated, iphone, unknown), menu)
        assertEquals(menu, menu.withDevices(listOf(iphone)))
    }
}
