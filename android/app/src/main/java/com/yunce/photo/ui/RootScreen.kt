package com.yunce.photo.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.yunce.photo.model.AppModel
import com.yunce.photo.model.Phase

@Composable
fun RootScreen(model: AppModel) {
    val colors = palette()
    LaunchedEffect(Unit) { model.bootstrap() }
    Box(Modifier.fillMaxSize().background(colors.bg)) {
        when (model.phase) {
            Phase.Booting -> BootScreen()
            Phase.Connect -> ConnectScreen(model)
            Phase.Library -> LibraryScreen(model)
        }
    }
}

@Composable
private fun BootScreen() {
    val colors = palette()
    Column(
        modifier = Modifier.fillMaxSize(),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = androidx.compose.foundation.layout.Arrangement.Center,
    ) {
        LiveMark(68.dp)
        Spacer(Modifier.height(18.dp))
        Text(
            "云册",
            color = colors.ink,
            fontSize = 28.sp,
            fontWeight = FontWeight.SemiBold,
            fontFamily = FontFamily.Serif,
        )
    }
}
