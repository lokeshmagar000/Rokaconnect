package com.rokaconnect.portal

import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.graphics.Bitmap
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.BatteryManager
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.animation.core.spring
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.graphics.drawOutline
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.delay

// ─────────────────────────────────────────────────────────────────────────────
// The open phone island, laid out like the Mac's (and like Control Center):
//   beside the camera: "Lock Mac 🔒 (camera) ☀ Keep awake" — round glass buttons in the status bar strip, so the
//   card looks joined to the top · then two battery tiles (Mac · this phone) · then Send files / Send photos.
//   A transfer strip shows above the tiles while something moves.
//   (No music here: Samsung phones already show what's playing in their own pop-up.)
// ─────────────────────────────────────────────────────────────────────────────

/** The open card is drawn at 88 % — text, tiles and buttons all shrink together. */
const val OPEN_SCALE = 0.88f

/** Height of the open card's content (without the camera clearance): tiles 58 + gap 10 + pills 56. */
fun pageHeight(m: IslandModel): Dp {
    val transfer = if (m.transfer.active) 58.dp else 0.dp
    return transfer + 124.dp
}

/** The whole open card: the buttons beside the camera, the transfer strip (while something moves), the Devices page. */
@Composable
fun OpenCard(m: IslandModel, ctx: Context, onTouch: () -> Unit) {
    val g = m.geo; val k = g.k * OPEN_SCALE
    Box(Modifier.fillMaxSize()) {
        CameraSideActions(m, ctx, k, onTouch)
        Column(
            Modifier.fillMaxSize().padding(top = g.textTop + 8.dp * k, start = 16.dp * k, end = 16.dp * k, bottom = 12.dp * k),
            verticalArrangement = Arrangement.spacedBy(10.dp * k),
        ) {
            if (m.transfer.active) TransferStrip(m.transfer, k, ctx, onTouch)
            DevicesPage(m, ctx, k)
        }
    }
}

// ── pieces ──────────────────────────────────────────────────────────────────

/** The file that is moving: name, progress, speed — and Pause / Resume and Cancel right on the island. */
@Composable
private fun TransferStrip(s: IslandState, k: Float, ctx: Context, onTouch: () -> Unit) {
    Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.height(48.dp * k)) {
        Box(Modifier.size(34.dp * k).clip(CircleShape).background(Color.White.copy(alpha = 0.1f)), contentAlignment = Alignment.Center) {
            Icon(if (s.incoming) RIcons.down else RIcons.up, null, tint = Palette.coral, modifier = Modifier.size(18.dp * k))
        }
        Column(Modifier.weight(1f).padding(horizontal = 10.dp)) {
            Text(s.title, color = Color.White, fontSize = (13 * k).sp, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Box(Modifier.padding(vertical = 4.dp).fillMaxWidth().height(4.dp).clip(CircleShape).background(Color.White.copy(alpha = 0.15f))) {
                Box(Modifier.fillMaxWidth(s.progress.coerceIn(0f, 1f)).fillMaxHeight().let { if (s.paused) it.background(Palette.orange) else it.background(Palette.gradient) })
            }
            // "42% · 34.6 MB/s" while moving, "Paused · 42%" when stopped
            val pct = "${(s.progress * 100).toInt()}%"
            Text(if (s.paused) "Paused · $pct" else if (s.rate.isNotEmpty()) "$pct · ${s.rate}" else pct,
                color = if (s.paused) Palette.orange else Color.White.copy(alpha = 0.65f), fontSize = (10.5 * k).sp, fontWeight = FontWeight.Medium, maxLines = 1)
        }
        if (s.ctl != 0L) {
            RoundButton(if (s.paused) RIcons.play else RIcons.pause, k) { onTouch(); Xfers.togglePause(ctx, s.ctl) }
            Spacer(Modifier.width(7.dp))
            RoundButton(RIcons.close, k) { onTouch(); Xfers.cancel(ctx, s.ctl) }
        }
    }
}

@Composable
private fun RoundButton(icon: ImageVector, k: Float, onClick: () -> Unit) {
    Box(Modifier.size(32.dp * k).clip(CircleShape).background(Color.White.copy(alpha = 0.14f)).press(onClick), contentAlignment = Alignment.Center) {
        Icon(icon, null, tint = Color.White, modifier = Modifier.size(15.dp * k))
    }
}

/** Lock Mac and Keep awake on each side of the camera, level with it: the icons next to the camera, the names
 *  on the outside, like the Mac island's "Lock Mac 🔒 [notch] 🔔 Ring phone". */
@Composable
private fun CameraSideActions(m: IslandModel, ctx: Context, k: Float, onTouch: () -> Unit) {
    val g = m.geo
    var awake by remember { mutableStateOf(MacState.awake.value) }
    LaunchedEffect(MacState.awake.value) { awake = MacState.awake.value }
    // where the camera is inside the card (the card is centred on it, but kept on screen)
    val cardW = g.expW * OPEN_SCALE
    val camX = g.pillCx - leftFor(g, cardW)
    val half = maxOf(g.holeW / 2, 10.dp) + 8.dp            // keep clear of the camera hole
    val size = minOf(28.dp * g.k, g.idleH - 4.dp)
    Box(Modifier.fillMaxWidth().height(g.idleH)) {
        // left: "Lock Mac" then the lock, ending just before the camera
        Row(Modifier.width((camX - half).coerceAtLeast(0.dp)).fillMaxHeight(), horizontalArrangement = Arrangement.End,
            verticalAlignment = Alignment.CenterVertically) {
            CircleAction(RIcons.lock, "Lock Mac", false, size, k, iconFirst = false) { onTouch(); MacState.command(ctx, "lock") }
        }
        // right: the sun then "Keep awake", starting just after the camera
        Row(Modifier.offset(x = camX + half).fillMaxHeight(), verticalAlignment = Alignment.CenterVertically) {
            CircleAction(RIcons.sun, if (awake) "Mac awake" else "Keep awake", awake, size, k) {
                onTouch(); val want = !awake; awake = want
                MacState.command(ctx, if (want) "awake-on" else "awake-off") { ok -> if (!ok) awake = !want }
            }
        }
    }
}

/** A round glass button with its name beside it. When on, the circle turns cream with a coral icon. */
@Composable
private fun CircleAction(icon: ImageVector, label: String, active: Boolean, size: Dp, k: Float, iconFirst: Boolean = true, onClick: () -> Unit) {
    Row(Modifier.press(onClick), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        val name: @Composable () -> Unit = {
            Text(label, color = if (active) Palette.orange else Color.White, fontSize = (11.5 * k).sp, fontWeight = FontWeight.SemiBold, maxLines = 1)
        }
        if (!iconFirst) name()
        Box(Modifier.size(size).glassPiece(CircleShape, active), contentAlignment = Alignment.Center) {
            Icon(icon, null, tint = if (active) Palette.coral else Color.White, modifier = Modifier.size(size * 0.5f))
        }
        if (iconFirst) name()
    }
}

@Composable
private fun DevicesPage(m: IslandModel, ctx: Context, k: Float) {
    val (phoneLevel, phoneCharging) = rememberPhoneBattery(ctx)
    val macLevel = MacState.battery.value
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(10.dp * k)) {
        BatteryTile(macLevel.takeIf { it >= 0 }, MacState.charging.value, RIcons.laptop, "Mac", "Not linked", 0, k, Modifier.weight(1f))
        BatteryTile(phoneLevel, phoneCharging, RIcons.phone, "This phone", "—", 1, k, Modifier.weight(1f))
    }
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(10.dp * k)) {
        ActionPill(RIcons.folder, "Send files", "To Mac", k, Modifier.weight(1f)) { m.expanded = false; m.onOpen(ACTION_PICK_FILES) }
        ActionPill(RIcons.photo, "Send photos", "To Mac", k, Modifier.weight(1f)) { m.expanded = false; m.onOpen(ACTION_PICK_PHOTOS) }
    }
}

/** A battery tile, like the Mac island's: name and percentage on top, a thin bar under it that fills when the
 *  island opens. The bar is white, red at 20 % or less; a ⚡ while charging. */
@Composable
private fun BatteryTile(level: Int?, charging: Boolean, icon: ImageVector, name: String, none: String, order: Int, k: Float, modifier: Modifier) {
    val fill = remember { Animatable(0f) }
    LaunchedEffect(level) { delay(60L + order * 70L); fill.animateTo((level ?: 0) / 100f, spring(dampingRatio = 0.78f, stiffness = 120f)) }
    val bar = if ((level ?: 100) <= 20) Color(0xFFFF5454) else Color.White
    val shape = RoundedCornerShape(29.dp * k)
    Column(modifier.height(58.dp * k).glassPiece(shape).padding(horizontal = 16.dp * k, vertical = 9.dp * k),
        verticalArrangement = Arrangement.SpaceBetween) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text(name, color = Color.White, fontSize = (13 * k).sp, fontWeight = FontWeight.SemiBold, maxLines = 1,
                overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f))
            if (charging) Text("⚡", fontSize = (10 * k).sp, color = Color.White)
            Text(level?.let { "$it%" } ?: none, color = Color.White.copy(alpha = if (level == null) 0.6f else 1f),
                fontSize = ((if (level == null) 11f else 13f) * k).sp, fontWeight = FontWeight.SemiBold, maxLines = 1)
        }
        Row(verticalAlignment = Alignment.CenterVertically) {
            Icon(icon, null, tint = Color.White, modifier = Modifier.size(15.dp * k))
            Spacer(Modifier.width(8.dp * k))
            Box(Modifier.weight(1f).height(4.dp).clip(CircleShape).background(Color.White.copy(alpha = 0.22f))) {
                if (level != null) Box(Modifier.fillMaxWidth(fill.value.coerceIn(0f, 1f)).fillMaxHeight().clip(CircleShape).background(bar))
            }
        }
    }
}

/** A quick action, like Control Center's Wi-Fi tile: an icon circle, a title and a small line under it. */
@Composable
private fun ActionPill(icon: ImageVector, title: String, subtitle: String, k: Float, modifier: Modifier, onClick: () -> Unit) {
    val shape = RoundedCornerShape(28.dp * k)
    Row(
        modifier.height(56.dp * k).glassPiece(shape).press(onClick).padding(start = 11.dp * k, end = 8.dp * k),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Box(Modifier.size(32.dp * k).clip(CircleShape).background(Color.White.copy(alpha = 0.2f))
            .border(1.dp, Color.White.copy(alpha = 0.5f), CircleShape), contentAlignment = Alignment.Center) {
            Icon(icon, null, tint = Color.White, modifier = Modifier.size(15.dp * k))
        }
        Spacer(Modifier.width(9.dp * k))
        Column {
            Text(title, color = Color.White, fontSize = (12.5 * k).sp, fontWeight = FontWeight.SemiBold, maxLines = 1)
            Text(subtitle, color = Color.White.copy(alpha = 0.8f), fontSize = (11 * k).sp, maxLines = 1)
        }
    }
}

/** Control Center-style glass on the black island: a frosted fill, a soft glow just inside the edge, and a thin rim
 *  that is brightest at the top-left and bottom-right corners (like the Mac island's tiles). Android can't blur what
 *  is behind a floating overlay on every phone, so the glass is drawn, not blurred. */
private fun Modifier.glassPiece(shape: androidx.compose.ui.graphics.Shape, active: Boolean = false): Modifier =
    this.clip(shape)
        .background(if (active) Palette.cream else Color.White.copy(alpha = 0.13f))
        .drawWithContent {
            drawContent()
            if (!active) {
                val outline = shape.createOutline(size, layoutDirection, this)
                // the inner glow: a few soft strokes, widest and faintest first (clipped to the shape)
                for ((w, a) in listOf(10f to 0.05f, 6f to 0.06f, 3f to 0.07f))
                    drawOutline(outline, Color.White.copy(alpha = a), style = Stroke(w.dp.toPx()))
            }
        }
        .border(1.2.dp, Brush.linearGradient(
            0f to Color.White.copy(alpha = 0.9f), 0.4f to Color.White.copy(alpha = 0.45f),
            0.6f to Color.White.copy(alpha = 0.45f), 1f to Color.White.copy(alpha = 0.8f)), shape)

@Composable
private fun Modifier.press(onClick: () -> Unit): Modifier {
    val src = remember { MutableInteractionSource() }
    val pressed by src.collectIsPressedAsState()
    val s by androidx.compose.animation.core.animateFloatAsState(if (pressed) 0.92f else 1f, spring(dampingRatio = 0.6f, stiffness = 600f), label = "press")
    return this.graphicsLayer { scaleX = s; scaleY = s }.clickable(interactionSource = src, indication = null, onClick = onClick)
}

// ── small helpers ───────────────────────────────────────────────────────────

@Composable
private fun rememberPhoneBattery(ctx: Context): Pair<Int?, Boolean> {
    fun read(): Pair<Int?, Boolean> {
        val i = ctx.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED)) ?: return null to false
        val lvl = i.getIntExtra(BatteryManager.EXTRA_LEVEL, -1); val scale = i.getIntExtra(BatteryManager.EXTRA_SCALE, 100)
        val st = i.getIntExtra(BatteryManager.EXTRA_STATUS, -1)
        return (if (lvl >= 0) lvl * 100 / scale else null) to (st == BatteryManager.BATTERY_STATUS_CHARGING || st == BatteryManager.BATTERY_STATUS_FULL)
    }
    var v by remember { mutableStateOf(read()) }
    LaunchedEffect(Unit) { while (true) { delay(10_000); v = read() } }
    return v
}

/** "Lok Bahadur's Buds2 Pro" → "Buds2 Pro". */
