package com.rokaconnect.portal

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.util.Base64
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/** [ctl]: it can be paused / cancelled (a file being sent, see Xfers). [paused]: stopped on purpose or interrupted — it can be resumed. */
data class Transfer(val id: Long, val title: String, val incoming: Boolean, val progress: Float, val status: String, val uri: Uri? = null,
                    val ctl: Boolean = false, val paused: Boolean = false)

/** Transfers + fly-animation requests, shared by the screen and the background service. */
object TransferLog {
    val items = mutableStateListOf<Transfer>()
    /** Latest send/receive, so the screen can play the fly animation. */
    val fly = mutableStateOf<Fly?>(null)
    private val main = Handler(Looper.getMainLooper())

    fun start(title: String, incoming: Boolean, status: String, ctl: Boolean = false): Long {
        val id = System.nanoTime()
        main.post {
            items.add(0, Transfer(id, title, incoming, 0f, status, ctl = ctl))
            if (items.size > 40) items.removeRange(40, items.size)
            IslandBus.update(IslandState(title, 0f, incoming, active = true, ctl = if (ctl) id else 0L))
        }
        return id
    }
    /** Stopped on purpose (or interrupted): keeps its progress, and its Resume button. */
    fun paused(id: Long, status: String) = edit(id) { it.copy(status = status, paused = true) }
    fun resumed(id: Long, status: String = "Sending…") = edit(id) { it.copy(status = status, paused = false) }
    fun queued(id: Long) = edit(id) { it.copy(status = "Waiting…", paused = false) }

    fun progress(id: Long, p: Float) = edit(id) { it.copy(progress = p) }
    /** Live speed on the row while moving, e.g. "12.4 MB/s · Sending…" (keeps the "…" so it still counts as running). */
    fun rate(id: Long, verb: String, rate: String) = edit(id) { if (it.status.endsWith("…")) it.copy(status = "$rate · $verb…") else it }
    fun done(id: Long, title: String? = null, status: String, uri: Uri? = null) = edit(id) { it.copy(title = title ?: it.title, progress = 1f, status = status, uri = uri ?: it.uri, ctl = false, paused = false) }
    fun failed(id: Long, msg: String) = edit(id) { it.copy(status = msg, progress = 0f, ctl = false, paused = false) }

    private fun edit(id: Long, f: (Transfer) -> Transfer) = main.post {
        val i = items.indexOfFirst { it.id == id }
        if (i < 0) return@post
        val t = f(items[i]); items[i] = t
        val finished = t.progress >= 1f && !t.status.endsWith("…") && !t.paused
        val failed = t.progress == 0f && !t.status.endsWith("…") && !t.paused
        val ctlId = if (t.ctl) t.id else 0L
        when {
            t.paused -> IslandBus.update(IslandState(t.title, t.progress, t.incoming, active = true, paused = true, ctl = ctlId))
            finished -> IslandBus.update(IslandState(t.title, 1f, t.incoming, done = true))
            failed -> IslandBus.update(IslandState())
            else -> IslandBus.update(IslandState(t.title, t.progress, t.incoming, active = true, ctl = ctlId,
            rate = t.status.substringBefore(" · ", "").takeIf { it.endsWith("MB/s") } ?: ""))   // "12.4 MB/s · Sending…"
        }
    }

    /** Activity → Clear: removes finished and failed items (anything still moving stays). */
    fun clearFinished() = main.post { items.removeAll { !it.status.endsWith("…") && !it.paused } }

    fun flyNow(uri: Uri?, incoming: Boolean) = main.post { fly.value = Fly(System.nanoTime(), uri, incoming) }
}

/**
 * How fast each link really was, measured on finished transfers of 20 MB or more (smaller ones are mostly setup
 * time). Kept per link and cable type, as a running average, in this app's private storage.
 */
object SpeedLog {
    private fun prefs(c: Context) = c.getSharedPreferences("speeds", Context.MODE_PRIVATE)
    /** "WIFI", "USB2", "USB3", "TURBO2", "TURBO3" — the link in use right now. */
    fun key(): String {
        val usb3 = MacState.cable.value >= 5000
        return when (LinkKind.current()) {
            LinkKind.WIFI -> "WIFI"
            LinkKind.USB -> if (usb3) "USB3" else "USB2"
            LinkKind.TURBO -> if (usb3) "TURBO3" else "TURBO2"
        }
    }
    fun record(c: Context, bytes: Long, secs: Double) {
        if (bytes < 20L * 1024 * 1024 || secs <= 0) return
        val mbs = (bytes / 1048576.0 / secs).toFloat()
        val p = prefs(c); val k = key()
        val old = p.getFloat(k, 0f)
        p.edit().putFloat(k, if (old <= 0f) mbs else old * 0.7f + mbs * 0.3f).apply()
    }
    /** Measured MB/s for a link, or null if nothing big went over it yet. */
    fun measured(c: Context, k: String): Float? = prefs(c).getFloat(k, 0f).takeIf { it > 0f }
}

/** What the Mac last told us about itself (battery, Keep awake), for the island's Devices page. */
object MacState {
    val battery = mutableStateOf(-1)          // -1 = not known yet
    val charging = mutableStateOf(false)
    val awake = mutableStateOf(false)
    val name = mutableStateOf("Mac")
    private val main = Handler(Looper.getMainLooper())
    fun update(b: Int, c: Boolean, a: Boolean, n: String) = main.post { battery.value = b; charging.value = c; awake.value = a; name.value = n }

    /** Speed of the USB cable to the Mac in Mb/s, as the Mac reads it (480 = USB 2, 5000+ = USB 3; 0 = unknown). */
    val cable = mutableStateOf(0)
    fun setCable(mbps: Int) = main.post { if (cable.value != mbps) cable.value = mbps }

    /** Sends a command to the Mac in the background ("lock", "awake-on", "awake-off"). */
    fun command(ctx: Context, name: String, done: (Boolean) -> Unit = {}) {
        val c = Link.client(ctx, emptyList()) ?: run { done(false); return }
        kotlin.concurrent.thread { val ok = runCatching { c.command(name) }.getOrDefault(false); main.post { done(ok) } }
    }
}

/** Pairing + where the Mac is, readable from anywhere (screen or service). */
object Link {
    private fun prefs(c: Context) = c.getSharedPreferences("portal", Context.MODE_PRIVATE)
    fun key(c: Context): ByteArray? = prefs(c).getString("key", null)?.let { Base64.decode(it, Base64.NO_WRAP) }
    fun paired(c: Context) = key(c) != null

    fun target(c: Context, found: List<MacFinder.Mac>): Pair<String, Int>? {
        // USB cable plugged in (the Mac set up `adb reverse`): go through the cable, it's much faster than Wi-Fi
        if (UsbLink.active) return "127.0.0.1" to Portal.PORT
        val p = prefs(c)
        p.getString("host", "")?.trim()?.takeIf { it.isNotEmpty() }?.let { h ->
            val parts = h.split(":"); return parts[0] to (parts.getOrNull(1)?.toIntOrNull() ?: Portal.PORT)
        }
        // the Mac we already talked to wins over whichever device answers the network search first
        val last = p.getString("lastHost", "")?.takeIf { it.isNotEmpty() }
        found.firstOrNull { it.host == last }?.let { return it.host to it.port }
        found.firstOrNull()?.let { return it.host to it.port }
        last?.let { return it to p.getInt("lastPort", Portal.PORT) }
        return p.getString("qrHost", "")?.takeIf { it.isNotEmpty() }?.let { it to p.getInt("qrPort", Portal.PORT) }
    }

    /** Where the Mac was last seen on the network (used when the app isn't open to search). */
    fun rememberHost(c: Context, host: String, port: Int) { prefs(c).edit().putString("lastHost", host).putInt("lastPort", port).apply() }

    fun client(c: Context, found: List<MacFinder.Mac>): PortalClient? {
        val k = key(c) ?: return null
        val (h, port) = target(c, found) ?: return null
        return PortalClient(c.applicationContext, h, port, k)
    }

    /** Receive files the Mac sends to this phone automatically, even with the app closed. */
    fun autoReceive(c: Context) = prefs(c).getBoolean("autoReceive", true)
    fun setAutoReceive(c: Context, on: Boolean) { prefs(c).edit().putBoolean("autoReceive", on).apply(); IslandBus.sync(c) }

    /** Keep the phone and Mac clipboards in sync automatically. */
    fun autoClip(c: Context) = prefs(c).getBoolean("autoClip", true)
    fun setAutoClip(c: Context, on: Boolean) { prefs(c).edit().putBoolean("autoClip", on).apply() }
}

/**
 * USB cable mode. When the phone is plugged into the Mac with USB debugging on, Rokaconnect on the Mac runs
 * `adb reverse`, so the Mac answers on 127.0.0.1 here — through the cable. This checks for that every 2 s
 * (a refused local connection costs almost nothing) and [Link.target] then prefers the cable over Wi-Fi.
 */
object UsbLink {
    @Volatile var active = false
        private set
    /** For the screen: true while the cable link is up. */
    val state = mutableStateOf(false)
    private val main = Handler(Looper.getMainLooper())
    @Volatile private var started = false

    fun start(ctx: Context) {
        if (started) return
        started = true
        val app = ctx.applicationContext
        kotlin.concurrent.thread(isDaemon = true, name = "usb-probe") {
            val pm = app.getSystemService(android.os.PowerManager::class.java)
            while (true) {
                // battery: no cable (or the screen is off) → nothing to look for, just wait
                val plugged = runCatching {
                    app.registerReceiver(null, android.content.IntentFilter(Intent.ACTION_BATTERY_CHANGED))
                        ?.getIntExtra(android.os.BatteryManager.EXTRA_PLUGGED, 0) ?: 0
                }.getOrDefault(0) != 0
                if (!AoaLink.active && (!plugged || !pm.isInteractive)) {
                    if (active) { active = false; main.post { state.value = false } }
                    Thread.sleep(5_000); continue
                }
                // something listening on 127.0.0.1:52341?
                val open = AoaLink.active || runCatching {
                    java.net.Socket().use { it.connect(java.net.InetSocketAddress("127.0.0.1", Portal.PORT), 300) }; true
                }.getOrDefault(false)
                // our own accessory link is trusted as is; anything else (adb's link — or another app squatting the
                // port) must first answer a real encrypted check-in with our pairing key before it counts as the Mac
                val ok = when {
                    !open -> false
                    AoaLink.active || active -> true
                    else -> Link.key(app)?.let { k -> runCatching { PortalClient(app, "127.0.0.1", Portal.PORT, k).list(); true }.getOrDefault(false) } ?: false
                }
                if (ok != active) { active = ok; main.post { state.value = ok } }
                Thread.sleep(2_000)
            }
        }
    }
}

/** Saves files the Mac sent straight to this phone ("direct" items), once each. */
object AutoReceiver {
    private val lock = Mutex()

    private fun seen(c: Context): MutableSet<String> =
        c.getSharedPreferences("portal", Context.MODE_PRIVATE).getStringSet("seen", emptySet())!!.toMutableSet()

    private fun markSeen(c: Context, key: String) {
        val p = c.getSharedPreferences("portal", Context.MODE_PRIVATE)
        val s = seen(c); s += key
        p.edit().putStringSet("seen", s.toList().takeLast(300).toSet()).apply()
    }

    /** Call with a fresh listing; downloads anything new that was sent directly to this phone. */
    suspend fun handle(c: Context, client: PortalClient, files: List<MacFile>) = lock.withLock {
        for (f in files.filter { it.direct }) {
            val k = "${f.id}:${f.name}:${f.size}"
            if (k in seen(c)) continue
            // already on its way (or paused): a cut-off one continues now that the Mac answers again
            if (Xfers.download(k) != null) { Xfers.resumeIfInterrupted(c, k); continue }
            // each file is its own transfer, with Pause / Resume / Cancel on the island and in the app (see Xfers)
            Xfers.enqueueDownload(c, k, f, "Saved to Downloads/Rokaconnect", client = { client },
                onDone = { uri ->
                    markSeen(c, k)
                    ArrivalFx.show(c, uri, f.name); TransferLog.flyNow(uri, incoming = true)    // the chosen arrival effect (Portal)
                },
                onGone = { markSeen(c, k) })                                                    // cancelled / no longer offered: not again
        }
    }
}

/** Starts the app with an action (used by the island's quick menu). */
fun openApp(c: Context, action: String? = null) {
    val i = Intent(c, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT)
    if (action != null) i.action = action
    c.startActivity(i)
}

const val ACTION_PICK_FILES = "com.rokaconnect.portal.PICK_FILES"
const val ACTION_PICK_PHOTOS = "com.rokaconnect.portal.PICK_PHOTOS"

