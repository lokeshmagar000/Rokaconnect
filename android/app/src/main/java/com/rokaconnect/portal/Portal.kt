package com.rokaconnect.portal

import android.content.ContentValues
import android.content.Context
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.provider.Settings
import org.json.JSONObject
import java.io.Closeable
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.InputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.security.MessageDigest
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * Rokaconnect Portal wire protocol — must match the Mac (PortalProtocol.swift).
 * One TCP connection per transfer. Each frame: 4-byte big-endian length, then a sealed
 * AES-256-GCM box laid out like CryptoKit's `combined`: 12-byte nonce | ciphertext | 16-byte tag.
 */
object Portal {
    const val SERVICE_TYPE = "_rokaportal._tcp."
    const val PORT = 52341
    const val CHUNK = 1 shl 20
    private const val ALPHABET = "ABCDEFGHJKMNPQRSTUVWXYZ23456789"

    fun normalize(code: String) = code.uppercase().filter { it in ALPHABET }

    fun pretty(code: String) = normalize(code).chunked(4).joinToString("-")

    /** SHA-256 iterated 50,000 times over "rokaconnect.portal.v1:" + code. */
    fun deriveKey(code: String): ByteArray {
        val md = MessageDigest.getInstance("SHA-256")
        var d = ("rokaconnect.portal.v1:" + normalize(code)).toByteArray(Charsets.UTF_8)
        repeat(50_000) { d = md.digest(d) }
        return d
    }

    fun deviceName(ctx: Context): String =
        Settings.Global.getString(ctx.contentResolver, Settings.Global.DEVICE_NAME)?.takeIf { it.isNotBlank() }
            ?: "${Build.MANUFACTURER.replaceFirstChar { it.uppercase() }} ${Build.MODEL}"
}

open class PortalException(message: String) : Exception(message)
/** The Mac didn't answer within the time we waited (an older Rokaconnect never answers the v2 hello). */
class PortalTimeout : PortalException("The Mac didn't answer")
/** The user paused / cancelled this file: the lanes were closed on purpose. */
class PausedException : PortalException("Paused")
class CancelledException : PortalException("Cancelled")

/** Pause / cancel switch for one file being sent; it also holds the connections so they can be cut at once. */
class XferControl {
    companion object { const val RUN = 0; const val PAUSED = 1; const val CANCELLED = 2 }
    @Volatile var state = RUN
    /** The file's fingerprint (known once sending has started); the Mac uses it to match a re-send with what it already has. */
    @Volatile var tid = ""
    private val conns = java.util.concurrent.CopyOnWriteArrayList<PortalConnection>()
    val stopped get() = state != RUN
    fun add(c: PortalConnection) { conns += c; if (stopped) c.close() }
    fun pause() { state = PAUSED; closeAll() }
    fun cancel() { state = CANCELLED; closeAll() }
    fun closeAll() { conns.forEach { it.close() } }
    fun reset() { state = RUN; conns.clear() }
    fun stopException(): PortalException = if (state == CANCELLED) CancelledException() else PausedException()
}

class PortalConnection(host: String, port: Int, private val key: ByteArray, bigBuffers: Boolean = true) : Closeable {
    private val socket = Socket().apply {
        // big buffers keep a cable busy while the next piece is being read and encrypted. Not for Wi-Fi uploads: fixing
        // the buffer switches Android's automatic tuning off, and the fixed size is often small (4 MB Wi-Fi → 4 MB/s)
        if (bigBuffers) { sendBufferSize = 4 shl 20; receiveBufferSize = 4 shl 20 }
    }
    private val input: DataInputStream
    private val output: DataOutputStream
    private val keySpec = SecretKeySpec(key, "AES")
    private val enc = Cipher.getInstance("AES/GCM/NoPadding")     // reused, not created per frame
    private val dec = Cipher.getInstance("AES/GCM/NoPadding")

    init {
        try {
            socket.connect(InetSocketAddress(host, port), 8_000)
        } catch (e: Exception) {
            throw PortalException("Can't reach the Mac. Is Rokaconnect running and on the same Wi-Fi?")
        }
        socket.soTimeout = 30_000
        socket.tcpNoDelay = true
        input = DataInputStream(socket.getInputStream().buffered(1 shl 20))
        output = DataOutputStream(socket.getOutputStream().buffered(1 shl 20))
    }

    /** How long a read may wait for the Mac (30 s normally). */
    fun timeout(ms: Int) { runCatching { socket.soTimeout = ms } }

    /** Small control frames (headers, "OK"): sealed and sent right away. */
    fun sendFrame(plain: ByteArray, offset: Int = 0, length: Int = plain.size) {
        output.write(seal(enc, keySpec, plain, offset, length)); output.flush()
    }

    /** Writes an already-sealed frame (from [seal]); call [flush] at the end. */
    fun writeSealed(frame: ByteArray) = output.write(frame)
    fun flush() = output.flush()

    /** Reads one frame without decrypting it (so another thread can decrypt while the next one arrives). */
    fun recvSealed(): ByteArray {
        val n = try { input.readInt() } catch (e: java.net.SocketTimeoutException) { throw PortalTimeout() } catch (e: Exception) {
            throw PortalException("The Mac closed the connection. Check the pairing code in Settings → Portal on the Mac.")
        }
        if (n <= 28 || n > Portal.CHUNK + 64) throw PortalException("Bad frame from Mac")
        return ByteArray(n).also { input.readFully(it) }
    }

    fun recvFrame(): ByteArray = open(dec, keySpec, recvSealed())

    override fun close() { runCatching { socket.close() } }

    companion object {
        private val random = SecureRandom()
        /** One wire frame: 4-byte length | 12-byte nonce | ciphertext | 16-byte tag (same as the Mac). */
        fun seal(c: Cipher, k: SecretKeySpec, plain: ByteArray, offset: Int, length: Int): ByteArray {
            val nonce = ByteArray(12).also(random::nextBytes)
            c.init(Cipher.ENCRYPT_MODE, k, GCMParameterSpec(128, nonce))
            val body = 12 + length + 16
            val out = ByteArray(4 + body)
            out[0] = (body ushr 24).toByte(); out[1] = (body ushr 16).toByte(); out[2] = (body ushr 8).toByte(); out[3] = body.toByte()
            System.arraycopy(nonce, 0, out, 4, 12)
            c.doFinal(plain, offset, length, out, 16)
            return out
        }
        fun open(c: Cipher, k: SecretKeySpec, body: ByteArray): ByteArray {
            c.init(Cipher.DECRYPT_MODE, k, GCMParameterSpec(128, body, 0, 12))
            return try { c.doFinal(body, 12, body.size - 12) } catch (e: Exception) { throw PortalException("Pairing code doesn't match this Mac") }
        }
    }
}

/** Measures speed for the status line ("12.4 MB/s"), updated about twice a second. */
class Speedometer(private val report: (String) -> Unit) {
    private val start = System.nanoTime(); private var last = 0L
    /** A finished transfer: remember how fast this link really was (see [SpeedLog]). */
    fun finish(ctx: Context, bytes: Long) = SpeedLog.record(ctx, bytes, (System.nanoTime() - start) / 1e9)
    @Synchronized fun tick(bytes: Long) {
        val now = System.nanoTime()
        if (now - last < 500_000_000L) return
        last = now
        val secs = (now - start) / 1e9
        if (secs > 0.3) report(String.format(java.util.Locale.US, "%.1f MB/s", bytes / 1048576.0 / secs))
    }
}

/** Keeps Wi-Fi in low-latency mode and the CPU awake while a transfer runs (Samsung saves power on Wi-Fi otherwise). */
object TransferLocks {
    private var count = 0
    private var wifi: android.net.wifi.WifiManager.WifiLock? = null
    private var cpu: android.os.PowerManager.WakeLock? = null
    @Synchronized fun <T> hold(ctx: Context, work: () -> T): T {
        if (count++ == 0) runCatching {
            val wm = ctx.applicationContext.getSystemService(android.net.wifi.WifiManager::class.java)
            wifi = wm.createWifiLock(android.net.wifi.WifiManager.WIFI_MODE_FULL_LOW_LATENCY, "rokaconnect:transfer").apply { setReferenceCounted(false); acquire() }
            val pm = ctx.applicationContext.getSystemService(android.os.PowerManager::class.java)
            cpu = pm.newWakeLock(android.os.PowerManager.PARTIAL_WAKE_LOCK, "rokaconnect:transfer").apply { setReferenceCounted(false); acquire(30 * 60_000L) }
        }
        try { return work() } finally {
            synchronized(this) { if (--count == 0) { runCatching { wifi?.release(); cpu?.release() }; wifi = null; cpu = null } }
        }
    }
}

/** [edge]: the Mac sent it through its screen edge at this height — the phone shows it coming in at the same height. */
data class MacFile(val id: Int, val name: String, val size: Long, val direct: Boolean = false, val edge: Float? = null)

/**
 * Half-downloaded files from the Mac (paused or cut off), by name and size → the hidden file in Downloads/Rokaconnect.
 * The next download of the same file continues it. Android removes hidden files left alone for a week by itself.
 */
object DlPartials {
    private fun prefs(c: Context) = c.getSharedPreferences("partials", Context.MODE_PRIVATE)
    private fun key(name: String, size: Long) = "$size|$name"
    fun get(c: Context, name: String, size: Long): Uri? = prefs(c).getString(key(name, size), null)?.let(Uri::parse)
    fun remember(c: Context, name: String, size: Long, uri: Uri) { prefs(c).edit().putString(key(name, size), uri.toString()).apply() }
    fun forget(c: Context, name: String, size: Long) { prefs(c).edit().remove(key(name, size)).apply() }
    /** Cancel: the piece goes too. */
    fun discard(c: Context, name: String, size: Long) {
        get(c, name, size)?.let { u -> runCatching { c.contentResolver.delete(u, null, null) } }
        forget(c, name, size)
    }
}

/** High-level operations against one Mac. All calls block; run them off the main thread. */
class PortalClient(private val ctx: Context, private val host: String, private val port: Int, private val key: ByteArray) {
    private object End
    private val END: Any = End

    private fun header(kind: String, name: String, size: Long, extra: JSONObject.() -> Unit = {}) = JSONObject().apply {
        put("kind", kind); put("name", name); put("size", size)
        put("transition", "classic"); put("ts", System.currentTimeMillis() / 1000.0)
        put("from", Portal.deviceName(ctx)); put("platform", "android")
        // battery for the Mac island's Devices widget
        ctx.getSystemService(android.os.BatteryManager::class.java)?.let { bm ->
            val pct = bm.getIntProperty(android.os.BatteryManager.BATTERY_PROPERTY_CAPACITY)
            if (pct in 0..100) { put("battery", pct); put("charging", bm.isCharging) }
        }
        put("side", EdgeSend.macSide(ctx))      // which side of the Mac this phone sits on (for edge send)
        put("fx", ArrivalFx.style(ctx)); put("fxAt", ArrivalFx.fxAt(ctx).toDouble())   // the arrival effect, newer pick wins
        extra()
    }.toString().toByteArray(Charsets.UTF_8)

    private fun expectOk(conn: PortalConnection) {
        val ack = String(conn.recvFrame(), Charsets.UTF_8)
        if (ack != "OK") throw PortalException("Mac didn't confirm")
    }

    /** Lists what the Mac offers. Also proves the pairing code is right. */
    fun list(): Pair<String, List<MacFile>> = PortalConnection(host, port, key).use { conn ->
        conn.sendFrame(header("list", "", 0))
        val j = JSONObject(String(conn.recvFrame(), Charsets.UTF_8))
        val arr = j.optJSONArray("files")
        val files = (0 until (arr?.length() ?: 0)).map {
            val f = arr!!.getJSONObject(it); MacFile(f.getInt("id"), f.getString("name"), f.getLong("size"), f.optBoolean("direct", false),
                if (f.has("edge")) f.getDouble("edge").toFloat() else null)
        }
        // a clipboard the Mac sent to this phone (menu bar → Send Clipboard to Phone)
        j.optString("clip").takeIf { it.isNotEmpty() && Link.autoClip(ctx) }?.let { ClipSync.applyFromMac(ctx, it, quiet = true) }
        // the Mac's island asked to ring this phone ("Ring phone")
        if (j.optBoolean("ring", false)) PhoneRinger.start(ctx)
        // the Mac's battery and Keep-awake state, for the island's Devices page
        if (j.has("fx")) ArrivalFx.adopt(ctx, j.optString("fx"), j.optDouble("fxAt", 0.0).toLong())   // picked on the Mac
        MacState.setCable(j.optInt("cable", 0))      // the USB cable's real speed (Mb/s), 0 = not on a cable
        if (j.has("macBattery")) MacState.update(j.optInt("macBattery", -1), j.optBoolean("macCharging"), j.optBoolean("macAwake"), j.optString("mac", "Mac"))
        j.optString("mac", "Mac") to files
    }

    /**
     * The live line: stays connected and hands every message the Mac pushes to [onEvent] — "hover" (a file is held
     * at the Mac's edge, with its height), "leave", "files" (something new to fetch) and "ping" (every few seconds,
     * so a dead line is noticed). Returns when the line drops; the caller reconnects.
     */
    fun watch(onEvent: (JSONObject) -> Unit) = PortalConnection(host, port, key).use { conn ->
        conn.sendFrame(header("watch", "", 0))
        while (true) onEvent(JSONObject(String(conn.recvFrame(), Charsets.UTF_8)))
    }

    /** A command for the Mac from the island's Devices page: "lock", "awake-on" or "awake-off". */
    fun command(name: String): Boolean = PortalConnection(host, port, key).use { conn ->
        conn.sendFrame(header("cmd", name, 0))
        String(conn.recvFrame(), Charsets.UTF_8) == "OK"
    }

    /** Asks the Mac for its clipboard text. */
    fun getClip(): String = PortalConnection(host, port, key).use { conn ->
        conn.sendFrame(header("clipget", "", 0))
        String(conn.recvFrame(), Charsets.UTF_8)
    }

    fun sendText(text: String, auto: Boolean = false) = PortalConnection(host, port, key).use { conn ->
        val bytes = text.toByteArray(Charsets.UTF_8)
        if (bytes.size > 5_000_000) throw PortalException("Text is too long")
        conn.sendFrame(header("text", if (auto) "auto-clipboard" else "Clipboard", bytes.size.toLong()))
        var i = 0
        while (i < bytes.size) { val n = minOf(Portal.CHUNK, bytes.size - i); conn.sendFrame(bytes, i, n); i += n }
        expectOk(conn)
    }

    /**
     * Sends one file. [edge]/[side]: an edge send (dragged off the phone's edge at this height).
     *
     * Over Wi-Fi the file goes through several connections at once ("lanes"): one TCP stream rarely fills a Wi-Fi link, four do.
     * The Mac remembers which 1 MB pieces arrived, so after a pause, a dropped connection or a closed app, sending
     * the same file again only sends what is missing. [ctl] pauses / cancels it from outside (the island, the app, the Mac).
     */
    fun sendFile(uri: Uri, edge: Float? = null, side: String? = null, ctl: XferControl = XferControl(),
                 onRate: (String) -> Unit = {}, progress: (Float) -> Unit): String = TransferLocks.hold(ctx) {
        val (name, size) = describe(uri)
        if (ctl.stopped) throw ctl.stopException()
        if (!sendParallel(uri, name, size, edge, side, ctl, onRate, progress)) sendPlain(uri, name, size, edge, side, ctl, onRate, progress)
        name
    }

    private class Sealed(val len: Int, val frame: ByteArray)

    /** Reads pieces of the file from any position (and, for the odd phone app that can't seek, one after the other). */
    private inner class ChunkSource(val uri: Uri, val size: Long) : Closeable {
        private val pfd = runCatching { ctx.contentResolver.openFileDescriptor(uri, "r") }.getOrNull()
        private val ch = pfd?.let { runCatching { java.io.FileInputStream(it.fileDescriptor).channel }.getOrNull() }
        val seekable: Boolean = ch?.let { c -> runCatching { size == 0L || (c.size() == size && c.read(java.nio.ByteBuffer.allocate(1), 0L) == 1) }.getOrDefault(false) } ?: false
        private var seq: InputStream? = null
        private var seqPos = 0L
        private val scratch by lazy { ByteArray(1 shl 16) }

        /** Reads [len] bytes from file position [off] into buf[at…]; returns how many it got. */
        fun read(off: Long, buf: ByteArray, at: Int, len: Int): Int {
            if (seekable) {
                val bb = java.nio.ByteBuffer.wrap(buf, at, len); var total = 0
                while (total < len) { val n = ch!!.read(bb, off + total); if (n < 0) break; total += n }
                return total
            }
            synchronized(this) {
                if (seq == null || off < seqPos) { runCatching { seq?.close() }; seq = ctx.contentResolver.openInputStream(uri) ?: throw PortalException("Can't open the file"); seqPos = 0 }
                val ins = seq!!
                while (seqPos < off) { val n = ins.read(scratch, 0, minOf(scratch.size.toLong(), off - seqPos).toInt()); if (n < 0) return 0; seqPos += n }
                var total = 0
                while (total < len) { val n = ins.read(buf, at + total, len - total); if (n < 0) break; total += n }
                seqPos += total
                return total
            }
        }
        override fun close() { runCatching { ch?.close() }; runCatching { pfd?.close() }; runCatching { seq?.close() } }
    }

    /** Same name + size + first and last bytes → the same file, so a later send can continue where this one stopped. */
    private fun fingerprint(src: ChunkSource, name: String, size: Long): String {
        val md = MessageDigest.getInstance("SHA-256")
        md.update("$name|$size|".toByteArray())
        val b = ByteArray(256 * 1024)
        val head = src.read(0, b, 0, minOf(b.size.toLong(), size).toInt()); md.update(b, 0, head)
        if (src.seekable && size > b.size) { val tail = minOf(64 * 1024L, size).toInt(); val n = src.read(size - tail, b, 0, tail); md.update(b, 0, n) }
        return md.digest().joinToString("") { "%02x".format(it) }.take(32)
    }

    private fun laneConn(ctl: XferControl, bigBuffers: Boolean): PortalConnection =
        PortalConnection(host, port, key, bigBuffers).also { ctl.add(it) }

    /** Reads the Mac's answer to our hello: the bit-map of the pieces it already has. */
    private fun readHave(conn: PortalConnection): ByteArray {
        val r = conn.recvFrame()
        if (String(r, Charsets.UTF_8) == "NOSPACE") throw PortalException("Not enough space on the Mac")
        return android.util.Base64.decode(JSONObject(String(r, Charsets.UTF_8)).getString("have"), android.util.Base64.NO_WRAP)
    }

    /** @return false when the Mac doesn't speak this (an older Rokaconnect): the caller then sends the plain way. */
    private fun sendParallel(uri: Uri, name: String, size: Long, edge: Float?, side: String?, ctl: XferControl,
                             onRate: (String) -> Unit, progress: (Float) -> Unit): Boolean = ChunkSource(uri, size).use { src ->
        val tid = fingerprint(src, name, size); ctl.tid = tid
        val total = ((size + Portal.CHUNK - 1) / Portal.CHUNK).toInt()
        fun lenOf(i: Int): Int = if (i == total - 1) (size - i.toLong() * Portal.CHUNK).toInt() else Portal.CHUNK
        val loopback = host == "127.0.0.1"                       // a cable: one stream already fills it
        val want = if (loopback || !src.seekable || size < 16L shl 20) 1 else 4
        fun hello(lane: Int) = header("file", name, size) {
            put("tid", tid); put("lane", lane); put("lanes", want)
            if (edge != null) { put("edge", edge.toDouble()); put("side", side ?: "right") }
        }
        val first = laneConn(ctl, loopback)
        val have: ByteArray = try {
            first.sendFrame(hello(0))
            first.timeout(6_000)                                  // an older Mac never answers: then use the plain way
            val h = try { readHave(first) } catch (e: PortalTimeout) { first.close(); if (ctl.stopped) throw ctl.stopException(); return@use false }
            first.timeout(30_000)
            h
        } catch (e: Exception) { first.close(); if (ctl.stopped) throw ctl.stopException(); throw e }

        val missing = ArrayList<Int>(); var haveBytes = 0L
        for (i in 0 until total) {
            val has = (i shr 3) < have.size && ((have[i shr 3].toInt() shr (i and 7)) and 1) == 1
            if (has) haveBytes += lenOf(i) else missing += i
        }
        progress(if (size > 0) haveBytes.toFloat() / size else 1f)
        val lanes = minOf(want, maxOf(1, missing.size))
        val next = java.util.concurrent.atomic.AtomicInteger(0)
        val sent = java.util.concurrent.atomic.AtomicLong(0)
        val done = java.util.concurrent.atomic.AtomicLong(haveBytes)
        val failure = java.util.concurrent.atomic.AtomicReference<Throwable?>(null)
        val speed = Speedometer(onRate)

        fun runLane(conn: PortalConnection) {
            val q = java.util.concurrent.ArrayBlockingQueue<Any>(4)
            // one thread reads and encrypts the next pieces while this one sends — disk, crypto and Wi-Fi all work at once
            val reader = kotlin.concurrent.thread(name = "portal-read") {
                try {
                    val c = Cipher.getInstance("AES/GCM/NoPadding"); val k = SecretKeySpec(key, "AES")
                    val buf = ByteArray(8 + Portal.CHUNK)
                    while (!ctl.stopped) {
                        val j = next.getAndIncrement(); if (j >= missing.size) break
                        val idx = missing[j]; val len = lenOf(idx)
                        for (b in 0 until 8) buf[b] = (idx.toLong() ushr (56 - 8 * b)).toByte()      // the piece number
                        if (src.read(idx.toLong() * Portal.CHUNK, buf, 8, len) != len) throw PortalException("File changed while sending")
                        q.put(Sealed(len, PortalConnection.seal(c, k, buf, 0, 8 + len)))
                    }
                    q.put(END)
                } catch (e: Throwable) { q.offer(e, 1, java.util.concurrent.TimeUnit.SECONDS) }
            }
            try {
                while (true) {
                    when (val item = q.take()) {
                        is Sealed -> {
                            conn.writeSealed(item.frame)
                            val s = sent.addAndGet(item.len.toLong()); val d = done.addAndGet(item.len.toLong())
                            progress(if (size > 0) d.toFloat() / size else 1f); speed.tick(s)
                        }
                        is Throwable -> throw item
                        else -> break
                    }
                }
                if (ctl.stopped) throw ctl.stopException()
                conn.sendFrame(ByteArray(8) { 0xFF.toByte() })      // "this lane has no more pieces"
                conn.timeout(120_000)                               // the Mac answers once ALL lanes' pieces are in
                expectOk(conn)
            } finally { reader.interrupt() }
        }

        val workers = (0 until lanes).map { lane ->
            kotlin.concurrent.thread(name = "portal-lane-$lane") {
                var conn: PortalConnection? = null
                try {
                    conn = if (lane == 0) first else laneConn(ctl, loopback).also { it.sendFrame(hello(lane)); readHave(it) }
                    runLane(conn)
                } catch (e: Throwable) {
                    failure.compareAndSet(null, e); ctl.closeAll()          // the other lanes stop too
                } finally { if (lane != 0) conn?.close() }
            }
        }
        workers.forEach { it.join() }
        first.close()
        if (ctl.stopped) throw ctl.stopException()
        failure.get()?.let { throw it }
        speed.finish(ctx, sent.get())
        true
    }

    /** The plain way (one connection, in order): for a Mac that only knows the first version of the protocol. */
    private fun sendPlain(uri: Uri, name: String, size: Long, edge: Float?, side: String?, ctl: XferControl,
                          onRate: (String) -> Unit, progress: (Float) -> Unit) {
        val conn = laneConn(ctl, true)
        conn.use {
            it.sendFrame(header("file", name, size) { if (edge != null) { put("edge", edge.toDouble()); put("side", side ?: "right") } })
            // a second thread reads and encrypts the next pieces while this one sends — disk, crypto and Wi-Fi all work at once
            val queue = java.util.concurrent.ArrayBlockingQueue<Any>(6)
            val reader = kotlin.concurrent.thread(name = "portal-read") {
                try {
                    val c = Cipher.getInstance("AES/GCM/NoPadding"); val k = SecretKeySpec(key, "AES")
                    val buf = ByteArray(Portal.CHUNK)
                    (ctx.contentResolver.openInputStream(uri) ?: throw PortalException("Can't open $name")).use { ins ->
                        var read = 0L
                        while (read < size) {
                            val n = readFully(ins, buf, minOf(buf.size.toLong(), size - read).toInt())
                            if (n <= 0) break
                            queue.put(PortalConnection.seal(c, k, buf, 0, n)); read += n
                        }
                    }
                    queue.put(END)
                } catch (e: Throwable) { queue.offer(e, 1, java.util.concurrent.TimeUnit.SECONDS) }
            }
            val speed = Speedometer(onRate)
            var sent = 0L
            try {
                while (true) {
                    when (val item = queue.take()) {
                        is ByteArray -> { it.writeSealed(item); sent += item.size - 32; progress(if (size > 0) sent.toFloat() / size else 1f); speed.tick(sent) }
                        is Throwable -> throw item
                        else -> break
                    }
                }
                it.flush()
            } catch (e: Exception) { if (ctl.stopped) throw ctl.stopException(); throw e } finally { reader.interrupt() }
            if (sent != size) throw PortalException("File changed while sending")
            expectOk(it)
            speed.finish(ctx, sent)
        }
    }

    /**
     * Downloads one item into Downloads/Rokaconnect and returns its content URI.
     *
     * Pause / resume: what arrived is kept as a hidden ("pending") file in Downloads/Rokaconnect and remembered in
     * [DlPartials]. The next try tells the Mac how much is already here ("offset") and the Mac sends only the rest.
     * [ctl] pauses or cancels it from outside (the island, the app or the Mac): it closes the connection.
     */
    fun download(file: MacFile, ctl: XferControl = XferControl(), onRate: (String) -> Unit = {}, progress: (Float) -> Unit): Uri = TransferLocks.hold(ctx) {
        val resolver = ctx.contentResolver
        // a piece of this very file from an earlier try?
        var partial: Uri? = DlPartials.get(ctx, file.name, file.size)
        var have = partial?.let { u -> runCatching { resolver.openFileDescriptor(u, "r")?.use { it.statSize } }.getOrNull() } ?: -1L
        if (partial != null && (have < 0 || have > file.size)) { runCatching { resolver.delete(partial!!, null, null) }; DlPartials.forget(ctx, file.name, file.size); partial = null; have = 0 }
        if (partial == null) have = 0
        if (ctl.stopped) throw ctl.stopException()
        val conn = PortalConnection(host, port, key).also { ctl.add(it) }
        var uri: Uri? = null
        var keep = false            // keep what arrived (paused / cut off), or delete it (failed for good)
        var got = 0L
        try {
            conn.sendFrame(header("get", file.id.toString(), 0) { if (have > 0) put("offset", have) })
            val meta = JSONObject(String(conn.recvFrame(), Charsets.UTF_8))
            if (meta.has("error")) throw PortalException("The Mac stopped offering this file")
            val name = meta.getString("name"); val size = meta.getLong("size")
            // an older Mac doesn't know "offset" (it starts from 0) — then start over too
            val start = if (have > 0 && meta.optLong("offset", 0L) == have && size == file.size) have else 0L
            ctl.tid = meta.optString("tid", "")
            // a file bigger than the phone's free space would only fail at the very end (after maybe 50 GB): stop now
            val free = runCatching { android.os.StatFs(Environment.getExternalStorageDirectory().path).availableBytes }.getOrDefault(Long.MAX_VALUE)
            if (size - start > free - 512L * 1024 * 1024) throw PortalException("Not enough space on this phone")
            uri = partial ?: resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, ContentValues().apply {
                put(MediaStore.Downloads.DISPLAY_NAME, name)
                put(MediaStore.Downloads.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS + "/Rokaconnect")
                put(MediaStore.Downloads.IS_PENDING, 1)
            }) ?: throw PortalException("Can't save to Downloads")
            DlPartials.remember(ctx, file.name, file.size, uri!!)
            keep = meta.has("offset")                       // only a Mac that can resume makes a piece worth keeping
            (resolver.openFileDescriptor(uri!!, "rw") ?: throw PortalException("Can't save to Downloads")).use { pfd ->
                java.io.FileOutputStream(pfd.fileDescriptor).channel.use { ch ->
                    ch.truncate(start); ch.position(start)
                    // a second thread decrypts and saves while the next pieces keep arriving
                    val queue = java.util.concurrent.ArrayBlockingQueue<Any>(6)
                    var failure: Throwable? = null
                    val writer = kotlin.concurrent.thread(name = "portal-write") {
                        try {
                            val c = Cipher.getInstance("AES/GCM/NoPadding"); val k = SecretKeySpec(key, "AES")
                            while (true) {
                                val item = queue.take(); if (item !is ByteArray) break
                                val bb = java.nio.ByteBuffer.wrap(PortalConnection.open(c, k, item))
                                while (bb.hasRemaining()) ch.write(bb)
                            }
                        } catch (e: Throwable) { failure = e }
                    }
                    val speed = Speedometer(onRate)
                    got = start
                    try {
                        progress(if (size > 0) got.toFloat() / size else 1f)
                        while (got < size && failure == null) {
                            val body = conn.recvSealed()
                            got += body.size - 28
                            if (got > size) throw PortalException("The Mac sent more than it said")   // never write past the size
                            queue.put(body)
                            progress(if (size > 0) got.toFloat() / size else 1f); speed.tick(got - start)
                        }
                    } finally { queue.put(END); writer.join() }
                    failure?.let { throw it }
                    speed.finish(ctx, got - start)
                }
            }
            conn.sendFrame("OK".toByteArray())
            resolver.update(uri!!, ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) }, null, null)
            DlPartials.forget(ctx, file.name, file.size)
            uri!!
        } catch (e: Exception) {
            val stopped = ctl.stopped
            when {
                // cancelled: what arrived goes
                ctl.state == XferControl.CANCELLED -> { uri?.let { u -> runCatching { resolver.delete(u, null, null) } }; DlPartials.discard(ctx, file.name, file.size) }
                // a Mac that can't resume: a piece would be no use
                uri != null && !keep -> { runCatching { resolver.delete(uri!!, null, null) }; DlPartials.forget(ctx, file.name, file.size) }
                // paused or cut off (or it failed before anything new arrived): the piece stays for next time
            }
            if (stopped) throw ctl.stopException()
            throw e
        } finally { conn.close() }
    }

    private fun describe(uri: Uri): Pair<String, Long> {
        var name = "file"; var size = -1L
        ctx.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { c ->
            if (c.moveToFirst()) {
                c.getColumnIndex(OpenableColumns.DISPLAY_NAME).takeIf { it >= 0 }?.let { c.getString(it)?.let { n -> name = n } }
                c.getColumnIndex(OpenableColumns.SIZE).takeIf { it >= 0 && !c.isNull(it) }?.let { size = c.getLong(it) }
            }
        }
        if (size < 0) {   // provider didn't say: count it
            size = 0
            ctx.contentResolver.openInputStream(uri)?.use { val b = ByteArray(1 shl 16); while (true) { val n = it.read(b); if (n < 0) break; size += n } }
        }
        return name to size
    }

    private fun readFully(ins: InputStream, buf: ByteArray, want: Int): Int {
        var total = 0
        while (total < want) { val n = ins.read(buf, total, want - total); if (n < 0) break; total += n }
        return total
    }
}
