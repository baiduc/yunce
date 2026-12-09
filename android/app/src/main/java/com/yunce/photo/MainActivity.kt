package com.yunce.photo

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import com.yunce.photo.ui.RootScreen
import com.yunce.photo.ui.YunCeTheme

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        val model = (application as YunCeApp).model
        setContent {
            YunCeTheme {
                RootScreen(model)
            }
        }
    }
}
