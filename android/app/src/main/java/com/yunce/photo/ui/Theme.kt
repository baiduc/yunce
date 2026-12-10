package com.yunce.photo.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.graphics.vector.PathBuilder
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.isSystemInDarkTheme

@Immutable
class Palette(
    val bg: Color,
    val ink: Color,
    val muted: Color,
    val elevated: Color,
    val line: Color,
    val live: Color,
    val onLive: Color,
    val danger: Color,
)

private val LightPalette = Palette(
    bg = Color.White,
    ink = Color(0xFF12110F),
    muted = Color(0xFF12110F).copy(alpha = 0.62f),
    elevated = Color(0xFF12110F).copy(alpha = 0.06f),
    line = Color(0xFF12110F).copy(alpha = 0.18f),
    live = Color(0xFF12110F),
    onLive = Color.White,
    danger = Color(0xFF12110F),
)

private val DarkPalette = Palette(
    bg = Color(0xFF000000),
    ink = Color(0xFFF4F1E8),
    muted = Color(0xFFF4F1E8).copy(alpha = 0.62f),
    elevated = Color(0xFFF4F1E8).copy(alpha = 0.08f),
    line = Color(0xFFF4F1E8).copy(alpha = 0.18f),
    live = Color(0xFFF4F1E8),
    onLive = Color(0xFF000000),
    danger = Color(0xFFF4F1E8),
)

val LocalPalette = staticCompositionLocalOf { LightPalette }

@Composable
fun palette(): Palette = LocalPalette.current

@Composable
fun YunCeTheme(content: @Composable () -> Unit) {
    val dark = isSystemInDarkTheme()
    val colors = if (dark) DarkPalette else LightPalette
    val scheme = if (dark) {
        darkColorScheme(
            background = colors.bg,
            surface = colors.bg,
            onBackground = colors.ink,
            onSurface = colors.ink,
            primary = colors.ink,
            onPrimary = colors.onLive,
        )
    } else {
        lightColorScheme(
            background = colors.bg,
            surface = colors.bg,
            onBackground = colors.ink,
            onSurface = colors.ink,
            primary = colors.ink,
            onPrimary = colors.onLive,
        )
    }
    CompositionLocalProvider(LocalPalette provides colors) {
        MaterialTheme(colorScheme = scheme, content = content)
    }
}

@Composable
fun LiveMark(size: Dp = 56.dp, modifier: Modifier = Modifier) {
    val color = palette().live
    Canvas(modifier.size(size)) {
        val stroke = (size.toPx() * 0.04f).coerceAtLeast(1.5f)
        drawCircle(color = color, radius = size.toPx() / 2f - stroke, style = androidx.compose.ui.graphics.drawscope.Stroke(stroke))
        drawCircle(
            color = color.copy(alpha = 0.55f),
            radius = size.toPx() * 0.31f,
            style = androidx.compose.ui.graphics.drawscope.Stroke((size.toPx() * 0.03f).coerceAtLeast(1.5f)),
        )
    }
}

@Composable
fun LiveButton(text: String, enabled: Boolean = true, onClick: () -> Unit) {
    val colors = palette()
    Button(
        onClick = onClick,
        enabled = enabled,
        modifier = Modifier.fillMaxWidth().height(52.dp),
        shape = RoundedCornerShape(14.dp),
        colors = ButtonDefaults.buttonColors(
            containerColor = colors.live,
            contentColor = colors.onLive,
            disabledContainerColor = colors.elevated,
            disabledContentColor = colors.muted,
        ),
    ) {
        Text(text, fontSize = 17.sp, fontWeight = FontWeight.SemiBold)
    }
}

@Composable
fun YunCeField(
    value: String,
    onValueChange: (String) -> Unit,
    placeholder: String,
    onSubmit: () -> Unit,
) {
    val colors = palette()
    BasicTextField(
        value = value,
        onValueChange = onValueChange,
        singleLine = true,
        textStyle = TextStyle(color = colors.ink, fontSize = 16.sp),
        keyboardOptions = KeyboardOptions(
            capitalization = KeyboardCapitalization.None,
            autoCorrectEnabled = false,
            keyboardType = KeyboardType.Uri,
            imeAction = ImeAction.Go,
        ),
        keyboardActions = KeyboardActions(onGo = { onSubmit() }),
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(12.dp))
            .background(colors.elevated)
            .padding(horizontal = 14.dp, vertical = 14.dp),
        decorationBox = { inner ->
            Box {
                if (value.isEmpty()) Text(placeholder, color = colors.muted, fontSize = 16.sp)
                inner()
            }
        },
    )
}

@Composable
fun CircleIconButton(
    icon: ImageVector,
    label: String,
    onClick: () -> Unit,
) {
    val colors = palette()
    Box(
        modifier = Modifier
            .size(40.dp)
            .clip(CircleShape)
            .background(colors.elevated)
            .clickable(onClick = onClick),
        contentAlignment = Alignment.Center,
    ) {
        Icon(icon, contentDescription = label, tint = colors.ink)
    }
}

val DownloadIcon: ImageVector = ImageVector.Builder(
    name = "Download",
    defaultWidth = 24.dp,
    defaultHeight = 24.dp,
    viewportWidth = 24f,
    viewportHeight = 24f,
).apply {
    addPath(
        pathData = PathBuilder().apply {
            moveTo(11f, 3f)
            horizontalLineTo(13f)
            verticalLineTo(11f)
            lineTo(16.2f, 7.8f)
            lineTo(17.6f, 9.2f)
            lineTo(12f, 14.8f)
            lineTo(6.4f, 9.2f)
            lineTo(7.8f, 7.8f)
            lineTo(11f, 11f)
            close()
            moveTo(4f, 17f)
            horizontalLineTo(6f)
            verticalLineTo(19f)
            horizontalLineTo(18f)
            verticalLineTo(17f)
            horizontalLineTo(20f)
            verticalLineTo(21f)
            horizontalLineTo(4f)
            close()
        }.nodes,
        fill = SolidColor(Color.Black),
    )
}.build()

val PauseIcon: ImageVector = ImageVector.Builder(
    name = "Pause",
    defaultWidth = 24.dp,
    defaultHeight = 24.dp,
    viewportWidth = 24f,
    viewportHeight = 24f,
).apply {
    addPath(
        pathData = PathBuilder().apply {
            moveTo(6f, 5f)
            horizontalLineTo(10f)
            verticalLineTo(19f)
            horizontalLineTo(6f)
            close()
            moveTo(14f, 5f)
            horizontalLineTo(18f)
            verticalLineTo(19f)
            horizontalLineTo(14f)
            close()
        }.nodes,
        fill = SolidColor(Color.Black),
    )
}.build()
