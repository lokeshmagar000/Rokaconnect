package com.rokaconnect.portal

import android.content.Context
import android.net.Uri
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import kotlin.concurrent.thread

/**
 * Files this phone sends to the Mac, with Pause, Resume and Cancel — from the phone's island, from the app, or from
 * the Mac's island. A paused or interrupted file keeps what already arrived on the Mac; resuming (or sending the same
 * file again, even after the app was closed) only sends the rest.
 */
object Xfers {
    /**
     * One file being sent ([uri]) or received from the Mac ([dl]). [onDone] runs when a received file is saved
     * (arrival effect, "seen" list); [onGone] when it ends for good without a file (cancelled, or the Mac stopped offering it).
     */
    class Job(
        val id: Long, val uri: Uri?, val edge: Float?, val side: String?, val doneStatus: String,
        val queued: Boolean, val client: () -> PortalClient?,
        val dl: MacFile? = null, val onDone: (Uri) -> Unit = {}, val onGone: () -> Unit = {},
    ) {
        val ctl = XferControl()
        @Volatile var running = false
        /** The Mac's island asked for the last stop (shows "Paused on Mac"). */
        @Volatile var byMac = false
    }

    private val jobs = ConcurrentHashMap<Long, Job>()
    /** Files from the app and Share go one after another (each already uses several connections); edge sends start at once. */
    private val serial = Executors.newSingleThreadExecutor { r -> Thread(r, "xfer-queue").apply { isDaemon = true } }
    /** Files from the Mac also come one after another, on their own line (so a send and a download can run together). */
    private val downloads = Executors.newSingleThreadExecutor { r -> Thread(r, "xfer-dl").apply { isDaemon = true } }

    fun enqueue(ctx: Context, uri: Uri, title: String, edge: Float? = null, side: String? = null, queued: Boolean = true,
                doneStatus: String = "Sent to Mac", client: () -> PortalClient?): Long {
        val id = TransferLog.start(title, incoming = false, status = if (queued) "Waiting…" else "Sending…", ctl = true)
        val job = Job(id, uri, edge, side, doneStatus, queued, client)
        jobs[id] = job
        launch(ctx.applicationContext, job)
        return id
    }

    /**
     * A file from the Mac, with Pause / Resume / Cancel. [key] identifies it (one job per file: a second listing of the
     * same file doesn't start it twice). Returns false when that file already has a job.
     */
    fun enqueueDownload(ctx: Context, key: String, f: MacFile, doneStatus: String, client: () -> PortalClient?,
                        onDone: (Uri) -> Unit = {}, onGone: () -> Unit = {}): Boolean {
        if (jobs.values.any { it.dl != null && dlKeys[it.id] == key }) return false
        val id = TransferLog.start(f.name, incoming = true, status = "Waiting…", ctl = true)
        val job = Job(id, null, f.edge, null, doneStatus, true, client, dl = f, onDone = onDone, onGone = onGone)
        jobs[id] = job; dlKeys[id] = key
        launch(ctx.applicationContext, job)
        return true
    }
    private val dlKeys = ConcurrentHashMap<Long, String>()

    /** The download job for this file, if any. */
    fun download(key: String): Job? = jobs.values.firstOrNull { it.dl != null && dlKeys[it.id] == key }

    /** A download that was cut off (not paused by anyone): the Mac is back, so it continues by itself. */
    fun resumeIfInterrupted(ctx: Context, key: String) {
        val j = download(key) ?: return
        if (!j.running && j.ctl.state == XferControl.RUN && isPaused(j.id)) { TransferLog.queued(j.id); launch(ctx.applicationContext, j) }
    }

    private fun remove(id: Long) { jobs.remove(id); dlKeys.remove(id) }

    private fun launch(ctx: Context, job: Job) {
        val body = Runnable { run(ctx, job) }
        when {
            job.dl != null -> downloads.execute(body)
            job.queued -> serial.execute(body)
            else -> thread(name = "xfer", block = body::run)
        }
    }

    private fun run(ctx: Context, job: Job) {
        val id = job.id
        when (job.ctl.state) {
            XferControl.CANCELLED -> return                                   // cancelled while waiting: already shown
            XferControl.PAUSED -> { TransferLog.paused(id, if (job.byMac) "Paused on Mac" else "Paused"); return }
        }
        job.running = true
        TransferLog.resumed(id, if (job.dl != null) "Receiving…" else "Sending…")
        try {
            val c = job.client() ?: throw PortalException("Mac not found")
            if (job.dl != null) {
                val saved = c.download(job.dl, job.ctl, onRate = { r -> TransferLog.rate(id, "Receiving", r) }) { p -> TransferLog.progress(id, p) }
                remove(id)
                TransferLog.done(id, status = job.doneStatus, uri = saved)
                job.onDone(saved)
            } else {
                val name = c.sendFile(job.uri!!, job.edge, job.side, job.ctl, onRate = { r -> TransferLog.rate(id, "Sending", r) }) { p -> TransferLog.progress(id, p) }
                remove(id)
                TransferLog.done(id, title = name, status = job.doneStatus)
            }
        } catch (e: PausedException) {
            TransferLog.paused(id, if (job.byMac) "Paused on Mac" else "Paused")
        } catch (e: CancelledException) {
            remove(id)
            TransferLog.failed(id, if (job.byMac) "Cancelled on Mac" else "Cancelled")
            job.onGone()
        } catch (e: SecurityException) {
            remove(id)
            TransferLog.failed(id, "Android no longer lets Rokaconnect read this file — share it again")
        } catch (e: Exception) {
            val msg = e.message ?: "Failed"
            // it had started (the Mac has a fingerprint of it) → what arrived is kept, and it can be resumed
            if (job.ctl.tid.isNotEmpty() && !msg.contains("space") && !msg.contains("changed") && !msg.contains("offering")) TransferLog.paused(id, "Interrupted · tap ▶ to continue")
            else { remove(id); TransferLog.failed(id, msg); if (msg.contains("offering")) job.onGone() }
        } finally { job.running = false }
    }

    private fun tellMac(job: Job, op: String) {
        val tid = job.ctl.tid
        if (tid.isEmpty()) return
        thread(name = "xfer-tell") { runCatching { job.client()?.command("$op:$tid") } }
    }

    fun isPaused(id: Long) = TransferLog.items.firstOrNull { it.id == id }?.paused == true
    fun togglePause(ctx: Context, id: Long) = if (isPaused(id)) resume(ctx, id) else pause(ctx, id)

    fun pause(ctx: Context, id: Long) {
        val j = jobs[id] ?: return
        j.byMac = false; j.ctl.pause()
        if (!j.running) TransferLog.paused(id, "Paused")
        tellMac(j, "xfer-pause")
    }

    fun resume(ctx: Context, id: Long) {
        val j = jobs[id] ?: return
        if (j.running) return
        j.byMac = false; j.ctl.reset()
        TransferLog.queued(id)
        launch(ctx.applicationContext, j)
    }

    fun cancel(ctx: Context, id: Long) {
        val j = jobs[id] ?: return
        j.byMac = false; j.ctl.cancel()
        tellMac(j, "xfer-cancel")                                              // the Mac deletes what it had received / stops offering it
        if (!j.running) {
            remove(id); TransferLog.failed(id, "Cancelled"); j.onGone()
            j.dl?.let { f -> thread(name = "xfer-discard") { DlPartials.discard(ctx.applicationContext, f.name, f.size) } }   // what had arrived here goes too
        }
    }

    /** The Mac's island or Settings paused / resumed / cancelled a file (pushed over the live line). */
    fun onMacOp(ctx: Context, op: String, tid: String) {
        val j = jobs.values.firstOrNull { it.ctl.tid == tid } ?: return
        when (op) {
            "pause" -> { j.byMac = true; j.ctl.pause(); if (!j.running) TransferLog.paused(j.id, "Paused on Mac") }
            "resume" -> if (!j.running && j.ctl.state != XferControl.CANCELLED) resume(ctx, j.id)
            "cancel" -> {
                j.byMac = true; j.ctl.cancel()
                if (!j.running) {
                    remove(j.id); TransferLog.failed(j.id, "Cancelled on Mac"); j.onGone()
                    j.dl?.let { f -> thread(name = "xfer-discard") { DlPartials.discard(ctx.applicationContext, f.name, f.size) } }
                }
            }
        }
    }
}
