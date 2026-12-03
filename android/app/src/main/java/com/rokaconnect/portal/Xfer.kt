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
    class Job(
        val id: Long, val uri: Uri, val edge: Float?, val side: String?, val doneStatus: String,
        val queued: Boolean, val client: () -> PortalClient?,
    ) {
        val ctl = XferControl()
        @Volatile var running = false
        /** The Mac's island asked for the last stop (shows "Paused on Mac"). */
        @Volatile var byMac = false
    }

    private val jobs = ConcurrentHashMap<Long, Job>()
    /** Files from the app and Share go one after another (each already uses several connections); edge sends start at once. */
    private val serial = Executors.newSingleThreadExecutor { r -> Thread(r, "xfer-queue").apply { isDaemon = true } }

    fun enqueue(ctx: Context, uri: Uri, title: String, edge: Float? = null, side: String? = null, queued: Boolean = true,
                doneStatus: String = "Sent to Mac", client: () -> PortalClient?): Long {
        val id = TransferLog.start(title, incoming = false, status = if (queued) "Waiting…" else "Sending…", ctl = true)
        val job = Job(id, uri, edge, side, doneStatus, queued, client)
        jobs[id] = job
        launch(ctx.applicationContext, job)
        return id
    }

    private fun launch(ctx: Context, job: Job) {
        val body = Runnable { run(ctx, job) }
        if (job.queued) serial.execute(body) else thread(name = "xfer", block = body::run)
    }

    private fun run(ctx: Context, job: Job) {
        val id = job.id
        when (job.ctl.state) {
            XferControl.CANCELLED -> return                                   // cancelled while waiting: already shown
            XferControl.PAUSED -> { TransferLog.paused(id, if (job.byMac) "Paused on Mac" else "Paused"); return }
        }
        job.running = true
        TransferLog.resumed(id)
        try {
            val c = job.client() ?: throw PortalException("Mac not found")
            val name = c.sendFile(job.uri, job.edge, job.side, job.ctl, onRate = { r -> TransferLog.rate(id, "Sending", r) }) { p -> TransferLog.progress(id, p) }
            jobs.remove(id)
            TransferLog.done(id, title = name, status = job.doneStatus)
        } catch (e: PausedException) {
            TransferLog.paused(id, if (job.byMac) "Paused on Mac" else "Paused")
        } catch (e: CancelledException) {
            jobs.remove(id)
            TransferLog.failed(id, if (job.byMac) "Cancelled on Mac" else "Cancelled")
        } catch (e: SecurityException) {
            jobs.remove(id)
            TransferLog.failed(id, "Allow Photos and videos in Rokaconnect → Setup")
        } catch (e: Exception) {
            val msg = e.message ?: "Failed"
            // it had started (the Mac has a fingerprint of it) → what arrived is kept, and it can be resumed
            if (job.ctl.tid.isNotEmpty() && !msg.contains("space") && !msg.contains("changed")) TransferLog.paused(id, "Interrupted · tap ▶ to continue")
            else { jobs.remove(id); TransferLog.failed(id, msg) }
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
        tellMac(j, "xfer-cancel")                                              // the Mac deletes what it had received
        if (!j.running) { jobs.remove(id); TransferLog.failed(id, "Cancelled") }
    }

    /** The Mac's island or Settings paused / resumed / cancelled a file (pushed over the live line). */
    fun onMacOp(ctx: Context, op: String, tid: String) {
        val j = jobs.values.firstOrNull { it.ctl.tid == tid } ?: return
        when (op) {
            "pause" -> { j.byMac = true; j.ctl.pause(); if (!j.running) TransferLog.paused(j.id, "Paused on Mac") }
            "resume" -> if (!j.running && j.ctl.state != XferControl.CANCELLED) resume(ctx, j.id)
            "cancel" -> { j.byMac = true; j.ctl.cancel(); if (!j.running) { jobs.remove(j.id); TransferLog.failed(j.id, "Cancelled on Mac") } }
        }
    }
}
