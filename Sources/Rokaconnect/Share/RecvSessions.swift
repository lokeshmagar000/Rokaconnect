import Foundation
import Network
import CryptoKit
import Darwin

// ─────────────────────────────────────────────────────────────────────────────
// Portal protocol v2 — files from the phone, in parallel and resumable.
//
//   • The phone opens several connections ("lanes") for one file. Each lane carries different 1 MB pieces, so one slow
//     Wi-Fi stream no longer caps the speed.
//   • Every piece is numbered, and the pieces that arrived are remembered on disk, in <folder>/.partial. If the
//     transfer breaks (Wi-Fi lost, app closed, paused, phone asleep) the phone sends the same file again later and
//     only the missing pieces travel.
//   • A lane's frames: 8 bytes piece number (big-endian) + the piece. A frame of just 8 × 0xFF means "this lane is done".
//   • The phone's first frame carries the header (with `tid`, a fingerprint of the file); the Mac answers with
//     {"have": "<base64 bit-map of the pieces it already has>"} (or "NOSPACE"), and at the very end with "OK".
// ─────────────────────────────────────────────────────────────────────────────

enum RecvError: Error { case noSpace, badTid, mismatch }

/// One file arriving from a phone (shared by all of its lanes).
final class RecvSession {
    let tid: String, name: String, size: Int64, chunks: Int
    let header: PortalHeader
    let partURL: URL, metaURL: URL
    private var fd: Int32
    private let lock = NSLock()
    private var bits: [UInt8]
    private var doneChunks = 0, doneBytes: Int64 = 0
    private var lanes: [UUID: NWConnection] = [:]
    private var hubID: UUID?
    private var paused = false, cancelled = false, finalizing = false, finalized = false, failedFinal = false
    private var runStart = Date(), runBytes: Int64 = 0
    private var lastReport = Date.distantPast, lastSave = Date()

    init(header: PortalHeader, tid: String, partURL: URL, metaURL: URL, fd: Int32, bits: [UInt8]) {
        self.header = header; self.tid = tid; self.name = (header.name as NSString).lastPathComponent
        self.size = header.size; self.chunks = Int((header.size + Int64(Portal.chunk) - 1) / Int64(Portal.chunk))
        self.partURL = partURL; self.metaURL = metaURL; self.fd = fd; self.bits = bits
        for i in 0..<chunks where Self.isSet(bits, i) { doneChunks += 1; doneBytes += Int64(chunkLength(i)) }
    }
    deinit { if fd >= 0 { close(fd) } }

    private static func isSet(_ b: [UInt8], _ i: Int) -> Bool { b[i >> 3] & (1 << UInt8(i & 7)) != 0 }
    func chunkLength(_ i: Int) -> Int { i == chunks - 1 ? Int(size - Int64(i) * Int64(Portal.chunk)) : Portal.chunk }

    var complete: Bool { lock.withLock { doneChunks == chunks } }
    /// Paused, cancelled or finished: lanes should stop waiting.
    var stopped: Bool { lock.withLock { paused || cancelled } }
    var isCancelled: Bool { lock.withLock { cancelled } }
    var progress: Double { lock.withLock { size > 0 ? Double(doneBytes) / Double(size) : 1 } }
    var hub: UUID? { lock.withLock { hubID } }
    func haveBase64() -> String { lock.withLock { Data(bits).base64EncodedString() } }
    var haveCount: Int { lock.withLock { doneChunks } }

    // MARK: lanes

    /// Registers a lane. `first` is true when it is the only one running (a new run: speed counting restarts).
    func addLane(_ c: NWConnection) -> (id: UUID, first: Bool) {
        lock.withLock {
            let id = UUID(); let first = lanes.isEmpty
            lanes[id] = c; paused = false      // the phone coming back means "resume"
            if first { runStart = Date(); runBytes = 0 }
            return (id, first)
        }
    }
    /// Unregisters a lane; returns how many are left.
    func removeLane(_ id: UUID) -> Int { lock.withLock { lanes[id] = nil; return lanes.count } }
    var laneCount: Int { lock.withLock { lanes.count } }
    func closeLanes() { let l = lock.withLock { Array(lanes.values) }; l.forEach { $0.cancel() } }
    func claimHub(_ id: UUID) { lock.withLock { hubID = id } }

    // MARK: pieces

    /// Writes one numbered piece (`plain` = 8 bytes of number + the piece) and remembers it.
    func store(_ plain: Data) throws {
        guard plain.count > 8 else { throw PortalError.badFrame }
        let idx64 = plain.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).bigEndian }
        guard idx64 < UInt64(chunks) else { throw PortalError.badFrame }
        let idx = Int(idx64), len = chunkLength(idx)
        guard plain.count - 8 == len else { throw PortalError.badFrame }
        let off = Int64(idx) * Int64(Portal.chunk)
        try plain.withUnsafeBytes { raw in
            var done = 0
            while done < len {
                let n = pwrite(fd, raw.baseAddress! + 8 + done, len - done, off_t(off) + off_t(done))
                if n < 0 { if errno == EINTR { continue }; throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                done += n
            }
        }
        lock.withLock {
            if !Self.isSet(bits, idx) { bits[idx >> 3] |= 1 << UInt8(idx & 7); doneChunks += 1; doneBytes += Int64(len); runBytes += Int64(len) }
        }
    }

    /// Tells the island how far we are: about twice a second (and the pieces list is saved every 3 s).
    func reportProgress() {
        let now = Date()
        var p = 0.0, rate = 0.0, hid: UUID?, save = false
        lock.withLock {
            // a late piece after Pause / Cancel must not flip the island back to "moving"
            guard !paused, !cancelled, now.timeIntervalSince(lastReport) > 0.5 else { return }
            lastReport = now; hid = hubID
            p = size > 0 ? Double(doneBytes) / Double(size) : 1
            let secs = now.timeIntervalSince(runStart)
            if secs > 0.4 { rate = Double(runBytes) / 1_048_576 / secs }
            if now.timeIntervalSince(lastSave) > 3 { lastSave = now; save = true }
        }
        if save { persist() }
        if let hid { DispatchQueue.main.async { TransferHub.shared.progress(hid, p, rate: rate) } }
    }

    /// The pieces that arrived, kept on disk (so a resume works even after the Mac app was closed).
    func persist() {
        // never after a cancel or once the file is finished (that would bring the deleted notes back)
        let (b, n, skip) = lock.withLock { (bits, doneChunks, cancelled || finalizing) }
        guard !skip else { return }
        let meta: [String: Any] = ["tid": tid, "name": name, "size": size, "have": Data(b).base64EncodedString(),
                                   "done": n, "from": header.from, "at": Date().timeIntervalSince1970]
        if let d = try? JSONSerialization.data(withJSONObject: meta) { try? d.write(to: metaURL, options: .atomic) }
    }

    // MARK: user controls (called by RecvSessions)

    func markPaused() { lock.withLock { paused = true } }
    func markCancelled() { lock.withLock { cancelled = true } }

    /// The first lane to see the whole file asks to finish it; the others wait. Returns true for the one that must do it.
    func beginFinalize() -> Bool { lock.withLock { if finalizing { return false }; finalizing = true; return true } }
    func endFinalize(ok: Bool) { lock.withLock { if ok { finalized = true } else { failedFinal = true } } }
    var finalState: (done: Bool, failed: Bool) { lock.withLock { (finalized, failedFinal) } }

    func closeFile() { lock.withLock { if fd >= 0 { fsync(fd); close(fd); fd = -1 } } }
    func discardFiles() { closeFile(); try? FileManager.default.removeItem(at: partURL); try? FileManager.default.removeItem(at: metaURL) }
}

/// All files that are arriving (or waiting to resume), by their fingerprint.
final class RecvSessions {
    static let shared = RecvSessions()
    private let lock = NSLock()
    private var sessions: [String: RecvSession] = [:]

    static var partialDir: URL { PortalReceiver.folder.appendingPathComponent(".partial", isDirectory: true) }
    static func validTid(_ s: String) -> Bool { (8...64).contains(s.count) && s.allSatisfy { $0.isHexDigit } }

    /// Finds the session for this file, or starts one (taking up where an earlier try stopped, if its pieces are still here).
    func attach(_ hdr: PortalHeader) throws -> RecvSession {
        guard let tid = hdr.tid?.lowercased(), Self.validTid(tid), hdr.size >= 0 else { throw RecvError.badTid }
        return try lock.withLock {
            if let s = sessions[tid], !s.isCancelled, s.size == hdr.size { return s }
            let dir = Self.partialDir
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let part = dir.appendingPathComponent(tid + ".part"), meta = dir.appendingPathComponent(tid + ".json")
            let chunks = Int((hdr.size + Int64(Portal.chunk) - 1) / Int64(Portal.chunk))
            var bits = [UInt8](repeating: 0, count: (chunks + 7) / 8)
            var existing: Int64 = 0
            // an earlier try left its pieces: take them over if they are for this very file
            let wantName = (hdr.name as NSString).lastPathComponent
            let partSize: Int64? = (try? part.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) }
            var saved: Data?
            if FileManager.default.fileExists(atPath: part.path), partSize == hdr.size,
               let d = try? Data(contentsOf: meta), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               (j["size"] as? NSNumber)?.int64Value == hdr.size, (j["name"] as? String) == wantName,
               let b64 = j["have"] as? String, let sv = Data(base64Encoded: b64), sv.count == bits.count { saved = sv }
            if let saved {
                bits = [UInt8](saved)
                for i in 0..<chunks {
                    guard bits[i >> 3] & (1 << UInt8(i & 7)) != 0 else { continue }
                    let last = i == chunks - 1
                    existing += last ? hdr.size - Int64(i) * Int64(Portal.chunk) : Int64(Portal.chunk)
                }
            } else {
                try? FileManager.default.removeItem(at: part); try? FileManager.default.removeItem(at: meta)
            }
            // a file bigger than the free space would only fail at the very end: say no straight away
            guard hdr.size - existing <= Safety.freeSpace(at: PortalReceiver.folder) else { throw RecvError.noSpace }
            let fd = open(part.path, O_WRONLY | O_CREAT, 0o644)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            if saved == nil { ftruncate(fd, off_t(hdr.size)) }          // a fresh file: its full size up front (sparse, so no disk is used yet)
            let s = RecvSession(header: hdr, tid: tid, partURL: part, metaURL: meta, fd: fd, bits: bits)
            sessions[tid] = s
            return s
        }
    }

    func session(_ tid: String) -> RecvSession? { lock.withLock { sessions[tid.lowercased()] } }
    func remove(_ s: RecvSession) { lock.withLock { if sessions[s.tid] === s { sessions[s.tid] = nil } } }

    /// Pause: lanes close, the pieces stay. `byPhone`: the phone asked (it already knows).
    func pause(_ tid: String, byPhone: Bool) {
        guard let s = session(tid) else { return }
        s.markPaused(); s.closeLanes(); s.persist()
        let hid = s.hub, p = s.progress          // the latest progress too (reports are only sent twice a second)
        DispatchQueue.main.async { if let hid { TransferHub.shared.update(hid) { $0.state = .paused; $0.progress = p; $0.note = byPhone ? "Paused on phone" : "Paused" } } }
        if !byPhone { EdgeWatch.shared.push(["e": "xfer", "op": "pause", "tid": s.tid]) }
    }

    /// Resume: asks the phone (through its live line) to send the rest. If the phone can't be reached the
    /// transfer waits, and sending the same file again from the phone continues it anyway.
    func resume(_ tid: String) {
        guard let s = session(tid) else { return }
        let hid = s.hub
        DispatchQueue.main.async { if let hid { TransferHub.shared.update(hid) { $0.state = .waiting; $0.note = "Waiting for phone…" } } }
        EdgeWatch.shared.push(["e": "xfer", "op": "resume", "tid": s.tid])
    }

    /// Cancel: lanes close and everything received so far is deleted.
    func cancel(_ tid: String, byPhone: Bool) {
        guard let s = session(tid) else { return }
        s.markCancelled(); s.closeLanes(); remove(s); s.discardFiles()
        let hid = s.hub
        DispatchQueue.main.async { if let hid { TransferHub.shared.finish(hid, error: byPhone ? "Cancelled on phone" : "Cancelled") } }
        if !byPhone { EdgeWatch.shared.push(["e": "xfer", "op": "cancel", "tid": s.tid]) }
    }

    /// A lane dropped and none are left: after a short grace (lanes may be reconnecting) it counts as interrupted.
    func laneGone(_ s: RecvSession) {
        guard s.laneCount == 0 else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, s.laneCount == 0, !s.stopped, !s.finalState.done, !s.complete else { return }
            s.persist()
            let hid = s.hub, p = s.progress
            DispatchQueue.main.async { if let hid { TransferHub.shared.update(hid) { if $0.state == .active || $0.state == .waiting { $0.state = .paused; $0.progress = p; $0.note = "Interrupted" } } } }
            _ = self
        }
    }

    /// Pieces left behind for more than a week are removed (called when the app starts).
    func sweep() {
        let dir = Self.partialDir
        guard let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for u in items {
            let m = (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if Date().timeIntervalSince(m) > 7 * 86_400 { try? FileManager.default.removeItem(at: u) }
        }
    }
}

/// Decrypts and saves one lane's pieces on its own thread, so the network never waits for the disk.
final class LaneWriter {
    private let s: RecvSession, key: SymmetricKey
    private let queue = DispatchQueue(label: "rokaconnect.portal.lane", qos: .userInitiated)
    private let window = DispatchSemaphore(value: 6)            // at most 6 MB waiting in memory per lane
    private let lock = NSLock(); private var failure: Error?
    init(_ s: RecvSession, key: SymmetricKey) { self.s = s; self.key = key }
    private func failed() -> Error? { lock.withLock { failure } }
    func add(_ body: Data) throws {
        if let e = failed() { throw e }
        window.wait()
        queue.async { [self] in
            defer { window.signal() }
            guard failed() == nil else { return }
            do { try s.store(try Portal.open(body, key)) }
            catch { lock.withLock { failure = error } }
        }
    }
    func finish() throws { queue.sync {}; if let e = failed() { throw e } }
    func cancel() { queue.sync {} }
}
