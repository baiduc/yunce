package com.yunce.photo.media

import org.junit.Assert.assertEquals
import org.junit.Test

class AccessTest {
    @Test
    fun onlyGrantedTypesOrSelectedItemsAreStillReadable() {
        assertEquals(LibraryAccess.None, Access.library(images = false, videos = false, selected = false))
        assertEquals(LibraryAccess.Limited, Access.library(images = true, videos = false, selected = false))
        assertEquals(LibraryAccess.Limited, Access.library(images = false, videos = true, selected = false))
        assertEquals(LibraryAccess.Limited, Access.library(images = false, videos = false, selected = true))
        assertEquals(LibraryAccess.Full, Access.library(images = true, videos = true, selected = true))
        assertEquals(LibraryAccess.Full, Access.library(images = true, videos = true, selected = false))
    }
}
