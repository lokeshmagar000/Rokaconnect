package com.rokaconnect.portal

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.graphics.Canvas
import android.graphics.PixelFormat
import android.graphics.drawable.GradientDrawable
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.view.DragEvent
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.View
import android.view.WindowManager
import kotlin.concurrent.thread

// ─────────────────────────────────────────────────────────────────────────────
// Edge send: hold the phone next to the Mac's screen and drag a photo off the phone's edge — straight from Samsung
// Gallery or any app that lets you drag — and it comes into the Mac through the screen edge.
//
// How: an invisible strip along the phone's edge (the side facing the Mac). Normally it lets every touch through
// (so the back gesture keeps working). When something starts being dragged, Android tells the strip, and it
// switches to catching for that one drag: it stays invisible (only the portal shows), tells the Mac the height
// (the Mac shows its tab there), and sends the photo when you let go. Then it lets touches through again.
// Reading the dropped photo needs Android's "Photos and videos" permission (asked in Setup).
// ─────────────────────────────────────────────────────────────────────────────

object EdgeSend {
    private fun prefs(c: Context) = c.getSharedPreferences("edge", Context.MODE_PRIVATE)
    /** Edge send on/off. */
    fun enabled(c: Context) = prefs(c).getBoolean("on", true)
    fun setEnabled(c: Context, on: Boolean) { prefs(c).edit().putBoolean("on", on).apply(); IslandBus.notifyChanged() }
    /** The Mac side the phone sits on: "right" (drag off the phone's LEFT edge) or "left" (drag off its RIGHT edge). */
    fun macSide(c: Context) = prefs(c).getString("side", "right") ?: "right"
    fun setMacSide(c: Context, side: String) { prefs(c).edit().putString("side", side).apply(); IslandBus.notifyChanged() }

    /** "Photos and videos" granted (needed to open what's dropped). */
    fun hasPermission(c: Context): Boolean = if (Build.VERSION.SDK_INT >= 33)
        c.checkSelfPermission(Manifest.permission.READ_MEDIA_IMAGES) == PackageManager.PERMISSION_GRANTED
    else c.checkSelfPermission(Manifest.permission.READ_EXTERNAL_STORAGE) == PackageManager.PERMISSION_GRANTED
    val permissions: Array<String> get() = if (Build.VERSION.SDK_INT >= 33)
        arrayOf(Manifest.permission.READ_MEDIA_IMAGES, Manifest.permission.READ_MEDIA_VIDEO) else arrayOf(Manifest.permission.READ_EXTERNAL_STORAGE)

    /**
     * The strip on screen. [client] finds the Mac when it's time to send. Add with [show], remove with [hide].
     */
    class Strip(private val ctx: Context, private val wm: WindowManager, private val type: Int, private val client: () -> PortalClient?) {
        private val main = Handler(Looper.getMainLooper())
        private val dp = ctx.resources.displayMetrics.density
        private var view: View? = null
        private lateinit var lp: WindowManager.LayoutParams
        private var lastHover = 0L
        private var over = false

        fun show() {
            if (view != null) return
            val v = View(ctx)          // invisible: only the portal effect shows, never a band along the edge
            lp = WindowManager.LayoutParams((56 * dp).toInt(), WindowManager.LayoutParams.MATCH_PARENT, type,   // wide enough that you needn't go right to the edge
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
                    WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE, PixelFormat.TRANSLUCENT).apply {
                gravity = Gravity.TOP or (if (macSide(ctx) == "left") Gravity.END else Gravity.START)
            }
            v.setOnDragListener { _, e -> onDrag(v, e); true }
            runCatching { wm.addView(v, lp) }.onSuccess { view = v }
        }

        fun hide() { view?.let { runCatching { wm.removeView(it) } }; view = null }

        /** Turn catching on (during a drag) or off (the rest of the time — touches pass through). */
        private fun catching(on: Boolean) {
            val v = view ?: return
            lp.flags = if (on) lp.flags and WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE.inv() else lp.flags or WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE
            runCatching { wm.updateViewLayout(v, lp) }
        }

        private fun onDrag(v: View, e: DragEvent) {
            val h = v.height.coerceAtLeast(1)
            when (e.action) {
                DragEvent.ACTION_DRAG_STARTED -> catching(enabled(ctx))
                DragEvent.ACTION_DRAG_ENTERED -> {
                    over = true
                    EdgePortal.hover(ctx, e.y / h)
                    v.performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY)
                    hover(e.y / h)
                }
                DragEvent.ACTION_DRAG_LOCATION -> {
                    EdgePortal.hover(ctx, e.y / h)                     // here: every move (it glides smoothly)
                    if (System.currentTimeMillis() - lastHover > 50) hover(e.y / h)    // the Mac: up to 20 a second
                }
                DragEvent.ACTION_DRAG_EXITED -> { over = false; command("edge-leave"); EdgePortal.leave(ctx) }
                DragEvent.ACTION_DROP -> {
                    over = false
                    v.performHapticFeedback(HapticFeedbackConstants.CONFIRM)
                    val uris = e.clipData?.let { cd -> (0 until cd.itemCount).mapNotNull { cd.getItemAt(it).uri } } ?: emptyList()
                    // the picture goes into the portal on this edge (the Mac shows it coming out of its own)
                    if (uris.isNotEmpty()) EdgePortal.show(ctx, uris[0], e.y / h, incoming = false, title = "To your Mac",
                        subtitle = if (uris.size == 1) nameOf(uris[0]) else "${uris.size} files")
                    send(uris.take(20), e.y / h)
                }
                DragEvent.ACTION_DRAG_ENDED -> { if (over) command("edge-leave"); over = false; catching(false) }
            }
        }

        /** Tells the Mac where the photo is held, so its tab appears at the same height. */
        private fun hover(y: Float) { lastHover = System.currentTimeMillis(); sendHover("edge-hover:${"%.3f".format(java.util.Locale.US, y.coerceIn(0f, 1f))}:${macSide(ctx)}") }

        // Messages to the Mac go out one at a time, in order (a new thread each used to let them overtake each other,
        // so the Mac's glow jumped back and forth). Heights waiting to go are replaced by the newest one.
        private val out = java.util.concurrent.ThreadPoolExecutor(1, 1, 10, java.util.concurrent.TimeUnit.SECONDS, java.util.concurrent.LinkedBlockingQueue())
            .apply { allowCoreThreadTimeOut(true) }               // its thread goes away when idle
        private val nextHover = java.util.concurrent.atomic.AtomicReference<String?>(null)
        private fun sendHover(name: String) {
            if (nextHover.getAndSet(name) != null) return          // one is already waiting: it now carries this height
            out.execute { nextHover.getAndSet(null)?.let { n -> runCatching { client()?.command(n) } } }
        }
        private fun command(name: String) { nextHover.set(null); out.execute { runCatching { client()?.command(name) } } }

        /** Sends the dropped files one after another, marked as edge sends (they land on the Mac's Desktop). */
        private fun send(uris: List<Uri>, y: Float) {
            if (uris.isEmpty()) return
            thread(name = "edge-send") {
                val c = client()
                for (u in uris) {
                    val id = TransferLog.start(nameOf(u), incoming = false, status = "Sending…")
                    if (!hasPermission(ctx)) { TransferLog.failed(id, "Allow Photos and videos in Rokaconnect → Setup"); continue }
                    if (c == null) { TransferLog.failed(id, "Mac not found"); continue }
                    try {
                        val name = c.sendFile(u, edge = y.coerceIn(0f, 1f), side = macSide(ctx), onRate = { r -> TransferLog.rate(id, "Sending", r) }) { p -> TransferLog.progress(id, p) }
                        TransferLog.done(id, title = name, status = "On your Mac's Desktop")
                    } catch (e: SecurityException) {
                        TransferLog.failed(id, "Allow Photos and videos in Rokaconnect → Setup")
                    } catch (e: Exception) { TransferLog.failed(id, e.message ?: "Failed") }
                }
            }
        }

        private fun nameOf(u: Uri): String = runCatching {
            ctx.contentResolver.query(u, arrayOf(android.provider.OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c -> if (c.moveToFirst()) c.getString(0) else null }
        }.getOrNull() ?: u.lastPathSegment?.substringAfterLast('/') ?: "Photo"
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// The edge effect on the phone — the same look as the Mac's (EdgeLanding.swift), at the edge that faces the Mac:
//   hover(y)          — something is held at an edge (here, or on the Mac): a soft rainbow glow lights up the edge at
//                       that height (Portal effect: half of the spinning portal ring), and what the Mac holds peeks in
//   leave()           — the drag moved away: it fades
//   show(incoming=…)  — a file comes OUT of the edge into the screen (incoming) or goes INTO it (sent)
// Drawn in its own window along the whole edge; it never takes touches. The window never moves: only the effect
// inside it glides to each new height (a smooth follow every frame), so frequent height updates look like one glide.
// ─────────────────────────────────────────────────────────────────────────────
object EdgePortal {
    private val main = Handler(Looper.getMainLooper())
    private var root: android.widget.FrameLayout? = null
    /** The part that moves up and down (the glow or ring, and the cards). */
    private var holder: android.widget.FrameLayout? = null
    /** The glow, or the ring with the Portal effect. */
    private var fx: View? = null
    private var hideRun: Runnable? = null
    private var holderH = 0
    private var opened = false              // the glow / ring has been opened (not closing)

    /** The item held at the Mac's edge, peeking through this edge (null = none). */
    private var peek: View? = null

    // the smooth follow: the effect moves part of the way to the newest height on every frame
    private var targetY = 0f
    private var curY = 0f
    private var lastFrame = 0L
    private var following = false
    private val follow = object : Runnable {
        override fun run() {
            val h = holder ?: run { following = false; return }
            val now = System.nanoTime()
            val dt = ((now - lastFrame) / 1e9f).coerceIn(0.001f, 0.05f); lastFrame = now
            curY += (targetY - curY) * (1f - kotlin.math.exp(-dt * 16f))      // the same feel at 60 or 120 Hz
            if (kotlin.math.abs(targetY - curY) < 0.5f) curY = targetY
            h.translationY = curY
            if (curY != targetY) h.postOnAnimation(this) else following = false
        }
    }

    /**
     * Something is held at an edge: light it up at that height (fades by itself 4 s after the last hover).
     * [thumb]: a picture of what the Mac is holding — it peeks in through this edge, following the height.
     */
    fun hover(ctx: Context, y: Float, thumb: android.graphics.Bitmap? = null) = main.post {
        val app = ctx.applicationContext
        val r = ensure(app, y) ?: return@post
        // open it once (restarting the opening on every move made it stutter)
        if (!opened) { opened = true; fx?.animate()?.scaleX(1f)?.scaleY(1f)?.alpha(1f)?.setDuration(280)?.start() }
        if (thumb != null && peek == null) {
            val d = app.resources.displayMetrics.density
            val left = onLeft(app)
            val c = card(app, thumb, "", "") { v -> (v * d).toInt() }
            c.findViewWithTag<View>("label")?.visibility = View.GONE
            r.addView(c, android.widget.FrameLayout.LayoutParams(android.widget.FrameLayout.LayoutParams.WRAP_CONTENT, android.widget.FrameLayout.LayoutParams.WRAP_CONTENT,
                (if (left) Gravity.START else Gravity.END) or Gravity.CENTER_VERTICAL))
            // 150 dp card at 0.75 = 112 dp; about 40 dp of it shows past the edge, like a corner poking through
            val peekX = 88 * d * (if (left) -1 else 1)
            c.translationX = peekX * 2.4f; c.scaleX = 0.75f; c.scaleY = 0.75f
            c.animate().translationX(peekX).setDuration(300).setInterpolator(android.view.animation.DecelerateInterpolator()).start()
            peek = c
        }
        closeLater(app, 4000)
    }

    /** The drag moved away without a drop. */
    fun leave(ctx: Context) = main.post { closeLater(ctx, 0) }

    fun show(ctx: Context, uri: Uri?, y: Float, incoming: Boolean, title: String, subtitle: String) {
        if (!android.provider.Settings.canDrawOverlays(ctx)) return
        val app = ctx.applicationContext
        thread(name = "edge-thumb") {
            val thumb = uri?.let { u -> runCatching { app.contentResolver.loadThumbnail(u, android.util.Size(360, 360), null) }.getOrNull() }
            main.post { runCatching { play(app, thumb, y, incoming, title, subtitle) } }
        }
    }

    /** The picture card with its caption — shared with the arrival portal. */
    fun card(ctx: Context, thumb: android.graphics.Bitmap?, title: String, subtitle: String, dp: (Float) -> Int): android.widget.LinearLayout {
        val card = android.widget.LinearLayout(ctx).apply { orientation = android.widget.LinearLayout.VERTICAL; gravity = Gravity.CENTER_HORIZONTAL }
        val frame = android.widget.FrameLayout(ctx).apply {
            background = GradientDrawable().apply { setColor(0xB3FFFFFF.toInt()); cornerRadius = dp(22f).toFloat() }   // a thin light rim
            setPadding(dp(2f), dp(2f), dp(2f), dp(2f)); elevation = dp(10f).toFloat()
        }
        val img: View = if (thumb != null) android.widget.ImageView(ctx).apply {
            setImageBitmap(thumb); scaleType = android.widget.ImageView.ScaleType.CENTER_CROP
            clipToOutline = true; outlineProvider = object : android.view.ViewOutlineProvider() {
                override fun getOutline(v: View, o: android.graphics.Outline) { o.setRoundRect(0, 0, v.width, v.height, dp(20f).toFloat()) }
            }
        } else android.widget.TextView(ctx).apply {         // not a picture: the file type, big, on cream
            text = (subtitle.ifEmpty { title }).substringAfterLast('.', "FILE").take(4).uppercase(); textSize = 26f; gravity = Gravity.CENTER
            setTextColor(0xFFF0805A.toInt()); typeface = android.graphics.Typeface.DEFAULT_BOLD
            background = GradientDrawable().apply { setColor(0xFFFFF1DE.toInt()); cornerRadius = dp(20f).toFloat() }
        }
        frame.addView(img, android.widget.FrameLayout.LayoutParams(dp(146f), dp(146f)))
        // its own size, not the caption's width (a short caption used to squeeze the picture)
        card.addView(frame, android.widget.LinearLayout.LayoutParams(android.widget.LinearLayout.LayoutParams.WRAP_CONTENT, android.widget.LinearLayout.LayoutParams.WRAP_CONTENT))
        val label = android.widget.LinearLayout(ctx).apply {
            orientation = android.widget.LinearLayout.VERTICAL; gravity = Gravity.CENTER_HORIZONTAL; tag = "label"
            background = GradientDrawable().apply { setColor(0x8C000000.toInt()); cornerRadius = dp(14f).toFloat() }
            setPadding(dp(10f), dp(4f), dp(10f), dp(5f))
            addView(android.widget.TextView(ctx).apply { text = title; textSize = 12f; setTextColor(android.graphics.Color.WHITE); typeface = android.graphics.Typeface.DEFAULT_BOLD; maxLines = 1; ellipsize = android.text.TextUtils.TruncateAt.MIDDLE; maxWidth = dp(190f) })
            if (subtitle.isNotEmpty()) addView(android.widget.TextView(ctx).apply { text = subtitle; textSize = 10.5f; setTextColor(0xA6FFFFFF.toInt()); maxLines = 1; ellipsize = android.text.TextUtils.TruncateAt.MIDDLE; maxWidth = dp(170f) })
        }
        card.addView(label, android.widget.LinearLayout.LayoutParams(android.widget.LinearLayout.LayoutParams.WRAP_CONTENT, android.widget.LinearLayout.LayoutParams.WRAP_CONTENT).apply { topMargin = dp(8f) })
        return card
    }

    private fun onLeft(ctx: Context) = EdgeSend.macSide(ctx) != "left"   // phone on the Mac's right → its LEFT edge faces the Mac

    /** The window along the edge (made once), with the effect moved towards height [y]. */
    private fun ensure(ctx: Context, y: Float): android.widget.FrameLayout? {
        if (!android.provider.Settings.canDrawOverlays(ctx)) return null
        val d = ctx.resources.displayMetrics.density
        fun dp(v: Float) = (v * d).toInt()
        val screenH = ctx.resources.displayMetrics.heightPixels
        holderH = dp(380f)
        val top = (screenH * y.coerceIn(0f, 1f) - holderH / 2f).coerceIn(-holderH / 4f, screenH - holderH * 0.75f)
        targetY = top
        root?.let { r ->
            if (!following) { following = true; lastFrame = System.nanoTime(); holder?.postOnAnimation(follow) }
            return r.getChildAt(0) as? android.widget.FrameLayout
        }
        val wm = ctx.getSystemService(WindowManager::class.java)
        val gravityEdge = if (onLeft(ctx)) Gravity.START else Gravity.END
        val lp = WindowManager.LayoutParams(dp(340f), WindowManager.LayoutParams.MATCH_PARENT, WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            PixelFormat.TRANSLUCENT).apply { gravity = Gravity.TOP or gravityEdge }
        val r = android.widget.FrameLayout(ctx).apply { clipChildren = false; clipToPadding = false }
        val h = android.widget.FrameLayout(ctx).apply { clipChildren = false; clipToPadding = false }
        r.addView(h, android.widget.FrameLayout.LayoutParams(android.widget.FrameLayout.LayoutParams.MATCH_PARENT, holderH, Gravity.TOP))
        // the Portal effect: half of the spinning ring, its centre on the screen edge. Every other effect: the glow.
        val f: View = if (ArrivalFx.style(ctx) == "portal") {
            PortalRingView(ctx).also { rg ->
                h.addView(rg, android.widget.FrameLayout.LayoutParams(dp(300f), dp(300f), gravityEdge or Gravity.CENTER_VERTICAL).apply {
                    if (onLeft(ctx)) leftMargin = -dp(150f) else rightMargin = -dp(150f)
                })
                rg.scaleX = 0.001f; rg.scaleY = 0.001f
            }
        } else {
            EdgeGlowView(ctx, onLeft(ctx)).also { g ->
                h.addView(g, android.widget.FrameLayout.LayoutParams(dp(150f), dp(380f), gravityEdge or Gravity.CENTER_VERTICAL))
                g.scaleY = 0.4f
            }
        }
        f.alpha = 0f
        wm.addView(r, lp)
        curY = top; h.translationY = top                    // just opened: start right there, no glide
        root = r; holder = h; fx = f
        return h
    }

    private fun closeLater(ctx: Context, ms: Long) {
        hideRun?.let(main::removeCallbacks)
        val run = Runnable {
            val r = root ?: return@Runnable
            opened = false
            peek?.animate()?.alpha(0f)?.setDuration(200)?.start()
            val f = fx
            val gone = {
                if (root === r) { runCatching { ctx.getSystemService(WindowManager::class.java).removeView(r) }; root = null; holder = null; fx = null; peek = null }
            }
            if (f is PortalRingView) f.animate().scaleX(0.001f).scaleY(0.001f).alpha(0f).setDuration(250).withEndAction(gone).start()
            else f?.animate()?.scaleY(0.4f)?.alpha(0f)?.setDuration(280)?.withEndAction(gone)?.start() ?: gone()
        }
        hideRun = run
        main.postDelayed(run, ms)
    }

    private fun play(ctx: Context, thumb: android.graphics.Bitmap?, y: Float, incoming: Boolean, title: String, subtitle: String) {
        val r = ensure(ctx, y) ?: return
        val d = ctx.resources.displayMetrics.density
        fun dp(v: Float) = (v * d).toInt()
        val left = onLeft(ctx)
        val dir = if (left) 1f else -1f                   // +1: "into the screen" is to the right
        opened = true; fx?.animate()?.scaleX(1f)?.scaleY(1f)?.alpha(1f)?.setDuration(240)?.start()
        peek?.let { p -> r.removeView(p) }; peek = null         // the real card takes over from the peeking one
        val card = card(ctx, thumb, title, subtitle, ::dp)
        val label = card.findViewWithTag<View>("label")
        r.addView(card, android.widget.FrameLayout.LayoutParams(android.widget.FrameLayout.LayoutParams.WRAP_CONTENT, android.widget.FrameLayout.LayoutParams.WRAP_CONTENT,
            (if (left) Gravity.START else Gravity.END) or Gravity.CENTER_VERTICAL))
        val out = dp(200f) * -dir; val rest = dp(46f) * dir          // outside = beyond the edge, rest = beside it
        if (incoming) {
            card.translationX = out.toFloat(); card.rotation = -8f * dir; card.scaleX = 0.4f; card.scaleY = 0.4f; label.alpha = 0f
            card.animate().translationX(rest.toFloat()).rotation(0f).scaleX(1f).scaleY(1f).setStartDelay(160).setDuration(560)
                .setInterpolator(android.view.animation.OvershootInterpolator(0.9f)).withEndAction { label.animate().alpha(1f).setDuration(180).start() }.start()
        } else {
            card.translationX = rest.toFloat()
            card.animate().translationX(out.toFloat()).rotation(-8f * dir).scaleX(0.4f).scaleY(0.4f).setStartDelay(150).setDuration(480)
                .setInterpolator(android.view.animation.AccelerateInterpolator()).start()
        }
        // the card fades, then the effect closes
        main.postDelayed({ card.animate().alpha(0f).setDuration(300).withEndAction { r.removeView(card) }.start() }, if (incoming) 2800L else 900L)
        closeLater(ctx, if (incoming) 3200L else 1300L)
    }
}

/**
 * The soft rainbow light along the screen edge while something is held there (the Mac's EdgeGlow): pastel colours
 * drifting slowly along the edge, brightest at the edge, fading into the screen and towards its top and bottom.
 */
class EdgeGlowView(ctx: Context, private val left: Boolean) : View(ctx) {
    private val colors = intArrayOf(0xFFFF9ECC.toInt(), 0xFFFFCC8C.toInt(), 0xFF9EF2C7.toInt(), 0xFF8CCCFF.toInt(), 0xFFC7A8FF.toInt(), 0xFFFF9ECC.toInt())
    private val colorPaint = android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG)
    private val corePaint = android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG)
    private val maskPaint = android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG).apply {
        xfermode = android.graphics.PorterDuffXfermode(android.graphics.PorterDuff.Mode.DST_IN)
    }
    private val m = android.graphics.Matrix()
    private var drift = 0f
    private val start = System.nanoTime()
    private val ticker = android.animation.ValueAnimator.ofFloat(0f, 1f).apply {
        duration = 1000; repeatCount = android.animation.ValueAnimator.INFINITE
        addUpdateListener {
            val t = (System.nanoTime() - start) / 1e9
            drift = kotlin.math.sin(t * Math.PI / 3.2).toFloat()          // up and down, 6.4 s a round, like the Mac
            invalidate()
        }
    }
    override fun onAttachedToWindow() { super.onAttachedToWindow(); if (!android.animation.ValueAnimator.areAnimatorsEnabled()) return; ticker.start() }
    override fun onDetachedFromWindow() { ticker.cancel(); super.onDetachedFromWindow() }

    override fun onSizeChanged(w: Int, h: Int, ow: Int, oh: Int) {
        // colours: twice the glow's height, repeating, slid up and down by the drift
        colorPaint.shader = android.graphics.LinearGradient(0f, 0f, 0f, h * 2f, colors, null, android.graphics.Shader.TileMode.MIRROR)
        val edgeX = if (left) 0f else w.toFloat()
        corePaint.shader = android.graphics.LinearGradient(edgeX, 0f, if (left) w * 0.4f else w * 0.6f, 0f, 0xBFFFFFFF.toInt(), 0, android.graphics.Shader.TileMode.CLAMP)
        // the fade: an oval centred on the edge — a circle gradient stretched tall
        val rx = w.toFloat()
        maskPaint.shader = android.graphics.RadialGradient(0f, 0f, rx, intArrayOf(0xFF000000.toInt(), 0x99000000.toInt(), 0), floatArrayOf(0f, 0.45f, 1f), android.graphics.Shader.TileMode.CLAMP).apply {
            setLocalMatrix(android.graphics.Matrix().apply { setScale(1f, h / 2f / rx); postTranslate(edgeX, h / 2f) })
        }
    }

    override fun onDraw(canvas: Canvas) {
        val w = width.toFloat(); val h = height.toFloat()
        if (w <= 0f || h <= 0f) return
        val layer = canvas.saveLayer(0f, 0f, w, h, null)
        m.setTranslate(0f, -h * 0.5f + drift * h * 0.5f); colorPaint.shader?.setLocalMatrix(m)
        canvas.drawRect(0f, 0f, w, h, colorPaint)
        canvas.drawRect(0f, 0f, w, h, corePaint)
        canvas.drawRect(0f, 0f, w, h, maskPaint)
        canvas.restoreToCount(layer)
    }
}
