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
// The open phone island: a transfer strip while something moves, then the Devices page —
//   battery rings (Mac · phone · earbuds) · earbuds noise control · Lock Mac / Keep Mac awake / Send files / Send photos.
//   (No music here: Samsung phones already show what's playing in their own pop-up.)
// ─────────────────────────────────────────────────────────────────────────────

/** The open card is drawn at 88 % — text, rings and buttons all shrink together. */
const val OPEN_SCALE = 0.88f

/** Height of the open card's content (without the camera clearance). */
fun pageHeight(m: IslandModel): Dp {
    val transfer = if (m.transfer.active) 58.dp else 0.dp
    val buds = if (BudsLink.name.value != null || BudsLink.problem.value == "permission") 46.dp else 0.dp
    return transfer + 222.dp + buds
}

/** The whole open card: the transfer strip (while something moves), then the Devices page. */
@Composable
fun OpenCard(m: IslandModel, ctx: Context, onTouch: () -> Unit) {
    val g = m.geo; val k = g.k * OPEN_SCALE
    Column(
        Modifier.fillMaxSize().padding(top = g.textTop + 8.dp * k, start = 16.dp * k, end = 16.dp * k, bottom = 12.dp * k),
        verticalArrangement = Arrangement.spacedBy(10.dp * k),
    ) {
        if (m.transfer.active) TransferStrip(m.transfer, k, ctx, onTouch)
        DevicesPage(m, ctx, k, onTouch)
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

@Composable
private fun DevicesPage(m: IslandModel, ctx: Context, k: Float, onTouch: () -> Unit) {
    val (phoneLevel, phoneCharging) = rememberPhoneBattery(ctx)
    val macLevel = MacState.battery.value
    val buds = BudsLink.name.value
    val budsLevel = listOfNotNull(BudsLink.left.value, BudsLink.right.value).minOrNull()
    Row(verticalAlignment = Alignment.CenterVertically) {
        Text("Your devices", color = Color.White, fontSize = (14 * k).sp, fontWeight = FontWeight.Bold, modifier = Modifier.weight(1f))
        Box(Modifier.size(7.dp).clip(CircleShape).background(if (macLevel >= 0) Palette.good else Color.White.copy(alpha = 0.3f)))
        Text(if (macLevel >= 0 && buds != null) "  All linked" else if (macLevel >= 0) "  Mac linked" else "  Not linked",
            color = Color.White.copy(alpha = 0.6f), fontSize = (11 * k).sp)
    }
    Row(Modifier.fillMaxWidth()) {
        Ring(macLevel.takeIf { it >= 0 }, MacState.charging.value, RIcons.laptop, "Mac", 0, k, Modifier.weight(1f))
        Ring(phoneLevel, phoneCharging, RIcons.phone, "This phone", 1, k, Modifier.weight(1f))
        Ring(budsLevel, false, RIcons.buds, if (buds != null) shortBuds(buds) else "Earbuds", 2, k, Modifier.weight(1f))
    }
    when {
        buds != null && BudsLink.problem.value == null -> NoiseSwitch(BudsLink.noise.value, k) { onTouch(); BudsLink.setNoise(it) }
        BudsLink.problem.value == "permission" -> ActionPill(RIcons.buds, "Allow earbuds controls", false, k, Modifier.fillMaxWidth()) { m.expanded = false; m.onOpen(null) }
        // Samsung's own earbuds app holds the control channel: its noise control is one tap away in Bluetooth settings
        buds != null && BudsLink.problem.value == "busy" -> ActionPill(RIcons.buds, "Noise control · Bluetooth settings", false, k, Modifier.fillMaxWidth()) {
            m.expanded = false; BudsLink.openBluetoothSettings(ctx)
        }
    }
    // quick actions
    var awake by remember { mutableStateOf(MacState.awake.value) }
    LaunchedEffect(MacState.awake.value) { awake = MacState.awake.value }
    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        ActionPill(RIcons.lock, "Lock Mac", false, k, Modifier.weight(1f)) { onTouch(); MacState.command(ctx, "lock") }
        ActionPill(RIcons.sun, if (awake) "Mac awake" else "Keep awake", awake, k, Modifier.weight(1f)) {
            onTouch(); val want = !awake; awake = want
            MacState.command(ctx, if (want) "awake-on" else "awake-off") { ok -> if (!ok) awake = !want }
        }
    }
    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        ActionPill(RIcons.folder, "Send files", false, k, Modifier.weight(1f)) { m.expanded = false; m.onOpen(ACTION_PICK_FILES) }
        ActionPill(RIcons.photo, "Send photos", false, k, Modifier.weight(1f)) { m.expanded = false; m.onOpen(ACTION_PICK_PHOTOS) }
    }
}

/** A battery ring that fills up with a spring; green / orange / red; a dot while charging. */
@Composable
private fun Ring(level: Int?, charging: Boolean, icon: ImageVector, name: String, order: Int, k: Float, modifier: Modifier) {
    val fill = remember { Animatable(0f) }
    LaunchedEffect(level) { delay(60L + order * 70L); fill.animateTo((level ?: 0) / 100f, spring(dampingRatio = 0.78f, stiffness = 120f)) }
    val color = when { level == null -> Color.White.copy(alpha = 0.3f); level <= 20 -> Color(0xFFFF5454); level <= 40 -> Color(0xFFFF9F1A); else -> Color(0xFF34D667) }
    Column(modifier, horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Box(Modifier.size(56.dp * k), contentAlignment = Alignment.Center) {
            Canvas(Modifier.fillMaxSize()) {
                val sw = 5.dp.toPx(); val inset = sw / 2
                val arc = Size(size.width - sw, size.height - sw)
                drawArc(Color.White.copy(alpha = 0.1f), 0f, 360f, false, Offset(inset, inset), arc, style = Stroke(sw))
                if (level != null) drawArc(color, -90f, 360f * fill.value, false, Offset(inset, inset), arc, style = Stroke(sw, cap = StrokeCap.Round))
            }
            Icon(icon, null, tint = Color.White.copy(alpha = if (level == null) 0.45f else 1f), modifier = Modifier.size(20.dp * k))
            if (charging) Box(Modifier.align(Alignment.TopEnd).size(14.dp * k).clip(CircleShape).background(color), contentAlignment = Alignment.Center) {
                Text("⚡", fontSize = (8 * k).sp, color = Color.Black)
            }
        }
        Text(level?.let { "$it%" } ?: "—", color = Color.White, fontSize = (13 * k).sp, fontWeight = FontWeight.Bold)
        Text(name, color = Color.White.copy(alpha = 0.55f), fontSize = (10 * k).sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}

/** Off · Noise cancelling · Ambient, with the highlight sliding to the picked one. */
@Composable
private fun NoiseSwitch(mode: Int?, k: Float, set: (Int) -> Unit) {
    val labels = listOf("Off", "Noise cancel", "Ambient")
    var width by remember { mutableIntStateOf(0) }
    val target = (mode ?: -1)
    val x by androidx.compose.animation.core.animateFloatAsState(if (target < 0) 0f else target.toFloat(), spring(dampingRatio = 0.8f, stiffness = 500f), label = "noise")
    Box(Modifier.fillMaxWidth().height(36.dp * k).clip(CircleShape).background(Color.White.copy(alpha = 0.08f)).padding(3.dp).onSizeChanged { width = it.width }) {
        if (target >= 0 && width > 0) {
            Box(Modifier.offset { androidx.compose.ui.unit.IntOffset((x * width / 3f).toInt(), 0) }
                .fillMaxHeight().fillMaxWidth(1f / 3f).clip(CircleShape).background(Palette.gradient))
        }
        Row(Modifier.fillMaxSize()) {
            labels.forEachIndexed { i, l ->
                Box(Modifier.weight(1f).fillMaxHeight().clip(CircleShape).press { set(i) }, contentAlignment = Alignment.Center) {
                    Text(l, color = if (mode == i) Palette.onAccent else Color.White.copy(alpha = 0.8f), fontSize = (11.5 * k).sp, fontWeight = FontWeight.SemiBold, maxLines = 1)
                }
            }
        }
    }
}

@Composable
private fun ActionPill(icon: ImageVector, title: String, active: Boolean, k: Float, modifier: Modifier, onClick: () -> Unit) {
    Row(
        modifier.height(36.dp * k).clip(RoundedCornerShape(12.dp))
            .background(if (active) Palette.coral.copy(alpha = 0.32f) else Color.White.copy(alpha = 0.08f))
            .border(1.dp, if (active) Palette.coral.copy(alpha = 0.7f) else Color.White.copy(alpha = 0.06f), RoundedCornerShape(12.dp))
            .press(onClick),
        horizontalArrangement = Arrangement.Center, verticalAlignment = Alignment.CenterVertically,
    ) {
        Icon(icon, null, tint = if (active) Palette.cream else Color.White, modifier = Modifier.size(15.dp * k))
        Spacer(Modifier.width(6.dp))
        Text(title, color = if (active) Palette.cream else Color.White, fontSize = (12 * k).sp, fontWeight = FontWeight.SemiBold, maxLines = 1)
    }
}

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
private fun shortBuds(n: String) = n.substringAfter("'s ").substringAfter("’s ")
