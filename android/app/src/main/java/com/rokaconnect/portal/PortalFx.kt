package com.rokaconnect.portal

import android.animation.ValueAnimator
import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.PixelFormat
import android.graphics.RadialGradient
import android.graphics.RectF
import android.graphics.Shader
import android.graphics.SweepGradient
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import kotlin.concurrent.thread
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.sin

// ─────────────────────────────────────────────────────────────────────────────
// The Rokaconnect portal on Android — drawn exactly like the Mac's PortalRing (PortalReceiver.swift):
// a soft coral glow, a dark core, a spinning orange → pink ring, two inner rings turning the other way,
// and twelve sparks orbiting it. Used at the screen edge (edge send) and under the camera (files arriving).
// ─────────────────────────────────────────────────────────────────────────────

private const val ORANGE = 0xFFFFC27A.toInt()
private const val CORAL = 0xFFF0805A.toInt()
private const val PINK = 0xFFE85A78.toInt()
private const val CREAM = 0xFFFFF1DE.toInt()

private fun withAlpha(c: Int, a: Float) = (((a.coerceIn(0f, 1f) * 255).toInt()) shl 24) or (c and 0x00FFFFFF)

/** The spinning portal ring. It turns by itself while it is on screen. */
class PortalRingView(ctx: Context) : View(ctx) {
    private var spin = 0f                       // degrees, like the Mac's `spin`
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val start = System.nanoTime()
    private val ticker = ValueAnimator.ofFloat(0f, 1f).apply {
        duration = 1000; repeatCount = ValueAnimator.INFINITE
        addUpdateListener { spin = (System.nanoTime() - start) / 1e9f * 245f; invalidate() }   // ≈ the Mac's 540° in 2.2 s
    }
    override fun onAttachedToWindow() { super.onAttachedToWindow(); ticker.start() }
    override fun onDetachedFromWindow() { ticker.cancel(); super.onDetachedFromWindow() }

    override fun onDraw(canvas: Canvas) {
        val cx = width / 2f; val cy = height / 2f; val r = minOf(width, height) / 2f
        if (r <= 0f) return
        val ring = intArrayOf(ORANGE, CORAL, PINK, CORAL, ORANGE)
        paint.style = Paint.Style.FILL
        // glow, dark core, inner pink light
        paint.shader = RadialGradient(cx, cy, r, withAlpha(CORAL, 0.45f), 0, Shader.TileMode.CLAMP); canvas.drawCircle(cx, cy, r, paint)
        paint.shader = null; paint.color = 0xFF0B0806.toInt(); canvas.drawCircle(cx, cy, r * 0.62f, paint)
        paint.shader = RadialGradient(cx, cy, r * 0.6f, withAlpha(PINK, 0.35f), 0, Shader.TileMode.CLAMP); canvas.drawCircle(cx, cy, r * 0.6f, paint)
        paint.style = Paint.Style.STROKE; paint.strokeCap = Paint.Cap.ROUND
        paint.shader = SweepGradient(cx, cy, ring, null)
        // the main ring
        canvas.save(); canvas.rotate(spin, cx, cy)
        paint.strokeWidth = r * 0.09f; canvas.drawCircle(cx, cy, r * 0.66f, paint)
        canvas.restore()
        // inner ring, the other way
        canvas.save(); canvas.rotate(-spin * 1.4f, cx, cy)
        paint.strokeWidth = r * 0.035f
        canvas.drawArc(RectF(cx - r * 0.5f, cy - r * 0.5f, cx + r * 0.5f, cy + r * 0.5f), 20f, 250f, false, paint)
        canvas.restore()
        // smallest ring, faster
        canvas.save(); canvas.rotate(spin * 2f, cx, cy)
        paint.strokeWidth = r * 0.025f; paint.alpha = 140
        canvas.drawArc(RectF(cx - r * 0.34f, cy - r * 0.34f, cx + r * 0.34f, cy + r * 0.34f), 200f, 200f, false, paint)
        paint.alpha = 255
        canvas.restore()
        // sparks
        paint.shader = null; paint.style = Paint.Style.FILL
        for (i in 0 until 12) {
            val ang = Math.toRadians((spin * 1.2f + i * 30f).toDouble())
            val rr = r * (0.78f + 0.08f * sin(i * 1.7 + spin / 40.0).toFloat())
            val dot = if (i % 3 == 0) CREAM else if (i % 2 == 0) ORANGE else PINK
            val sz = r * (0.018f + 0.012f * (i % 3))
            paint.color = withAlpha(dot, 0.5f + 0.5f * abs(sin(i + spin / 60.0)).toFloat())
            canvas.drawCircle(cx + rr * cos(ang).toFloat(), cy + rr * sin(ang).toFloat(), sz, paint)
        }
    }
}

/**
 * Files arriving (not through the edge): the Mac's "portal" arrival — the portal spins open just under the camera,
 * the file grows out of it and drops towards you, then the portal closes and the card fades.
 * Timeline (2.2 s), like the Mac: 0–18 % open · 18–60 % file out · 62–80 % close · 85–100 % fade.
 */
object ArrivalPortal {
    private val main = Handler(Looper.getMainLooper())

    fun show(ctx: Context, uri: Uri?, label: String) {
        if (!android.provider.Settings.canDrawOverlays(ctx)) return
        val app = ctx.applicationContext
        thread(name = "portal-thumb") {
            val thumb = uri?.let { u -> runCatching { app.contentResolver.loadThumbnail(u, android.util.Size(360, 360), null) }.getOrNull() }
            main.post { runCatching { play(app, thumb, label) } }
        }
    }

    private fun play(ctx: Context, thumb: Bitmap?, label: String) {
        val wm = ctx.getSystemService(WindowManager::class.java)
        val dm = ctx.resources.displayMetrics; val d = dm.density
        fun dp(v: Float) = (v * d).toInt()
        val root = android.widget.FrameLayout(ctx).apply { clipChildren = false }
        val ringSize = dp(260f)
        val centerY = dm.heightPixels * 0.24f; val landY = dm.heightPixels * 0.42f
        val ring = PortalRingView(ctx).apply { scaleX = 0.001f; scaleY = 0.001f; alpha = 0f }
        root.addView(ring, android.widget.FrameLayout.LayoutParams(ringSize, ringSize, Gravity.CENTER_HORIZONTAL or Gravity.TOP).apply { topMargin = (centerY - ringSize / 2).toInt() })
        val card = EdgePortal.card(ctx, thumb, title = label, subtitle = "", dp = ::dp).apply { alpha = 0f }
        root.addView(card, android.widget.FrameLayout.LayoutParams(android.widget.FrameLayout.LayoutParams.WRAP_CONTENT, android.widget.FrameLayout.LayoutParams.WRAP_CONTENT, Gravity.CENTER_HORIZONTAL or Gravity.TOP).apply { topMargin = (centerY - dp(90f)).toInt() })
        val lp = WindowManager.LayoutParams(WindowManager.LayoutParams.MATCH_PARENT, WindowManager.LayoutParams.MATCH_PARENT, WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN, PixelFormat.TRANSLUCENT)
        wm.addView(root, lp)
        // the 2.2 s timeline, frame by frame (same curves as the Mac)
        fun seg(t: Float, a: Float, b: Float) = ((t - a) / (b - a)).coerceIn(0f, 1f)
        fun easeOut(x: Float) = 1 - (1 - x) * (1 - x) * (1 - x)
        fun back(x: Float): Float { val c1 = 1.70158f; val c3 = c1 + 1; val y = x - 1; return 1 + c3 * y * y * y + c1 * y * y }
        val drop = landY - centerY
        ValueAnimator.ofFloat(0f, 1f).apply {
            duration = 2200
            addUpdateListener { a ->
                val t = a.animatedValue as Float
                val open = back(seg(t, 0f, 0.18f)) * (1 - easeOut(seg(t, 0.62f, 0.8f)))
                ring.scaleX = maxOf(0.001f, open); ring.scaleY = maxOf(0.001f, open); ring.alpha = open.coerceIn(0f, 1f)
                val out = back(seg(t, 0.18f, 0.6f))
                card.scaleX = 0.05f + 0.95f * out; card.scaleY = card.scaleX
                card.rotation = -25f * (1 - out)
                card.translationY = drop * out
                card.alpha = if (t < 0.18f) 0f else 1 - seg(t, 0.85f, 1f)
            }
            addListener(object : android.animation.AnimatorListenerAdapter() {
                override fun onAnimationEnd(a: android.animation.Animator) { runCatching { wm.removeView(root) } }
            })
            start()
        }
        // a soft buzz as the file lands
        main.postDelayed({ root.performHapticFeedback(android.view.HapticFeedbackConstants.CONFIRM) }, 1300)
    }
}

/**
 * Files arriving (not through the edge) — the same choice of effects as the Mac (Settings → Portal there):
 * "portal" (the ring), "rainbow", "volcano", "plane", "fade", or "off". Picked on the phone under Portal.
 */
object ArrivalFx {
    /** The same effects as the Mac, same names: Off = a plain fade (the Mac's "Effects" switch off). */
    val styles = listOf("portal" to "Portal", "rainbow" to "Rainbow", "plane" to "Paper plane", "volcano" to "Volcano", "classic" to "Classic", "off" to "Off")
    private fun prefs(c: Context) = c.getSharedPreferences("portalfx", Context.MODE_PRIVATE)
    fun style(c: Context) = (prefs(c).getString("style", "portal") ?: "portal").let { if (it == "fade") "off" else it }
    /** When it was last picked (ms since 1970) — the newer pick wins when the phone and the Mac sync. */
    fun fxAt(c: Context) = prefs(c).getLong("at", 0L)

    /** Picked here: save it, and tell the Mac straight away (it switches too). */
    fun setStyle(c: Context, s: String) {
        val at = System.currentTimeMillis()
        prefs(c).edit().putString("style", s).putLong("at", at).apply()
        MacState.command(c, "fx:$s:$at")
    }
    /** Picked on the Mac: take it if it's newer than ours. */
    fun adopt(c: Context, s: String, at: Long) {
        if (at <= fxAt(c) || styles.none { it.first == s }) return
        prefs(c).edit().putString("style", s).putLong("at", at).apply()
        picked.value = s
    }
    /** For the Portal section on screen (updates when the Mac changes it). */
    val picked = androidx.compose.runtime.mutableStateOf<String?>(null)

    /** [edgeY]: the file came through the screen edge at this height — the effect starts beyond that edge. */
    fun show(ctx: Context, uri: Uri?, label: String, style: String = style(ctx), edgeY: Float? = null) {
        if (style != "off" && style == "portal" && edgeY == null) { ArrivalPortal.show(ctx, uri, label); return }
        if (!android.provider.Settings.canDrawOverlays(ctx)) return
        val app = ctx.applicationContext
        thread(name = "fx-thumb") {
            val thumb = uri?.let { u -> runCatching { app.contentResolver.loadThumbnail(u, android.util.Size(360, 360), null) }.getOrNull() }
            Handler(Looper.getMainLooper()).post { runCatching { Flight.play(app, if (style == "off") "fade" else style, thumb, label, edgeY) } }
        }
    }
}

/**
 * The Mac's FlightView on Android: the card flies along a curve to just below the middle of the screen.
 *   rainbow — a thick rainbow trail behind it · volcano — it bursts up from below with flying sparks
 *   plane   — a paper plane flies the curve, then turns into the card · fade — it simply appears there
 * Same curves and timing as the Mac: 1.2 s flight, rests, fades out at 3.2 s.
 */
private object Flight {
    fun play(ctx: Context, style: String, thumb: Bitmap?, label: String, edgeY: Float? = null) {
        val wm = ctx.getSystemService(WindowManager::class.java)
        val dm = ctx.resources.displayMetrics; val d = dm.density
        fun dp(v: Float) = (v * d).toInt()
        val w = dm.widthPixels.toFloat(); val h = dm.heightPixels.toFloat()
        var end = android.graphics.PointF(w / 2, h * 0.42f)
        var (start, ctrl) = when (style) {
            "fade" -> end to end
            "volcano" -> android.graphics.PointF(end.x, h + 120 * d) to android.graphics.PointF(end.x - 120 * d, end.y + 200 * d)
            else -> android.graphics.PointF(-120 * d, end.y + 160 * d) to android.graphics.PointF(end.x * 0.4f, end.y - 280 * d)
        }
        if (edgeY != null) {               // through the edge that faces the Mac, at the height it crossed
            val left = EdgeSend.macSide(ctx) != "left"
            val y = (h * edgeY).coerceIn(140 * d, h - 140 * d)
            end = android.graphics.PointF(if (left) 150 * d else w - 150 * d, y)
            start = if (style == "fade") end else android.graphics.PointF(if (left) -140 * d else w + 140 * d, y)
            ctrl = if (style == "fade") end else android.graphics.PointF((start.x + end.x) / 2, y + (if (style == "volcano") 220 else -200) * d)
        }
        fun pt(u: Float): android.graphics.PointF {
            val a = (1 - u) * (1 - u); val b = 2 * (1 - u) * u; val c = u * u
            return android.graphics.PointF(a * start.x + b * ctrl.x + c * end.x, a * start.y + b * ctrl.y + c * end.y)
        }
        var t = 0f
        val root = android.widget.FrameLayout(ctx)
        // trail, sparks and the plane are drawn here; the card is a real view on top
        val fx = object : View(ctx) {
            val paint = Paint(Paint.ANTI_ALIAS_FLAG)
            override fun onDraw(c: Canvas) {
                val p = pt(t)
                if (style == "rainbow") {
                    val path = android.graphics.Path().apply { moveTo(start.x, start.y); var u = 0f; while (u <= t) { val q = pt(u); lineTo(q.x, q.y); u += 0.02f }; lineTo(p.x, p.y) }
                    paint.style = Paint.Style.STROKE; paint.strokeWidth = 16 * d; paint.strokeCap = Paint.Cap.ROUND; paint.strokeJoin = Paint.Join.ROUND
                    paint.shader = android.graphics.LinearGradient(0f, 0f, 0f, h, intArrayOf(0xFFFF3B30.toInt(), 0xFFFF9500.toInt(), 0xFFFFCC00.toInt(), 0xFF34C759.toInt(), 0xFF007AFF.toInt(), 0xFFAF52DE.toInt()), null, Shader.TileMode.CLAMP)
                    paint.alpha = ((1 - maxOf(0f, (t - 0.8f) * 4)) * 255).toInt().coerceIn(0, 255)
                    c.drawPath(path, paint); paint.shader = null; paint.alpha = 255
                }
                if (style == "volcano") {
                    paint.style = Paint.Style.FILL
                    val cols = intArrayOf(0xFFFF3B30.toInt(), 0xFFFF9500.toInt(), 0xFFFFCC00.toInt())
                    for (i in 0 until 28) {
                        val ang = i / 28.0 * 2 * Math.PI; val r = (40 + (i % 5) * 28) * d * t
                        paint.color = cols[i % 3]; paint.alpha = (maxOf(0f, 1 - t) * 0.9f * 255).toInt()
                        c.drawCircle(p.x + (cos(ang) * r).toFloat(), p.y + (sin(ang) * r).toFloat() - 30 * d * t, (10 + (i % 4) * 4) * d / 2, paint)
                    }
                    paint.alpha = 255
                }
                if (style == "plane" && t < 0.8f) {
                    // a white paper plane, nose to the right, turning as it flies
                    c.save(); c.translate(p.x, p.y); c.rotate(-20 + 50 * t); val s = 27 * d
                    paint.style = Paint.Style.FILL; paint.color = android.graphics.Color.WHITE; paint.setShadowLayer(8 * d, 0f, 2 * d, 0x66000000)
                    c.drawPath(android.graphics.Path().apply { moveTo(s, 0f); lineTo(-s, -s * 0.75f); lineTo(-s * 0.45f, 0f); lineTo(-s, s * 0.75f); close() }, paint)
                    paint.clearShadowLayer(); c.restore()
                }
            }
        }
        root.addView(fx, android.widget.FrameLayout.LayoutParams(android.widget.FrameLayout.LayoutParams.MATCH_PARENT, android.widget.FrameLayout.LayoutParams.MATCH_PARENT))
        val card = EdgePortal.card(ctx, thumb, title = label, subtitle = "", dp = { v -> (v * d).toInt() }).apply { alpha = 0f }
        root.addView(card, android.widget.FrameLayout.LayoutParams(android.widget.FrameLayout.LayoutParams.WRAP_CONTENT, android.widget.FrameLayout.LayoutParams.WRAP_CONTENT))
        wm.addView(root, WindowManager.LayoutParams(WindowManager.LayoutParams.MATCH_PARENT, WindowManager.LayoutParams.MATCH_PARENT, WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN, PixelFormat.TRANSLUCENT))
        // the Mac's timing curve (0.2, 0.8, 0.3, 1) over 1.2 s
        ValueAnimator.ofFloat(0f, 1f).apply {
            duration = 1200; interpolator = android.view.animation.PathInterpolator(0.2f, 0.8f, 0.3f, 1f)
            addUpdateListener { a ->
                t = a.animatedValue as Float
                val p = pt(t)
                val planeOn = style == "plane" && t < 0.8f
                val sc = if (style == "plane") minOf(1f, 0.5f + (t - 0.8f) * 5).coerceAtLeast(0.01f) else 0.6f + 0.4f * t
                card.alpha = if (planeOn) 0f else 1f
                card.scaleX = sc; card.scaleY = sc
                card.translationX = p.x - card.width / 2f; card.translationY = p.y - card.height / 2f
                fx.invalidate()
            }
            start()
        }
        Handler(Looper.getMainLooper()).postDelayed({ root.animate().alpha(0f).setDuration(500).withEndAction { runCatching { wm.removeView(root) } }.start() }, 3200)
        Handler(Looper.getMainLooper()).postDelayed({ root.performHapticFeedback(android.view.HapticFeedbackConstants.CONFIRM) }, 900)
    }
}
