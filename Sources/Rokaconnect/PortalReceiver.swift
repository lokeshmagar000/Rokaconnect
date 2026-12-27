import Foundation
import Network
import AppKit
import AVFoundation
import SwiftUI
import CryptoKit
import os

/// Transfer speed log (Console.app → "Rokaconnect" → category Transfer), e.g. "sent x.mov 300 MB in 9.1 s = 33 MB/s".
let transferLog = Logger(subsystem: "com.rokaconnect.app", category: "Transfer")

final class PortalReceiver: ObservableObject {
    @Published var status = "Starting…"
    @Published var code: String
    @Published var lastReceived = ""
    private var listener: NWListener?
    private var key: SymmetricKey
    private let landing = PortalLanding()
    /// Everything that arrives from a phone lands in one folder on the Desktop: ~/Desktop/RokaConnect.
    static let folder = (FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
                         ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop"))
        .appendingPathComponent("RokaConnect", isDirectory: true)

    init() {
        let c = UserDefaults.standard.string(forKey: "portalCode") ?? Portal.newCode()
        UserDefaults.standard.set(c, forKey: "portalCode")
        code = c; key = Portal.key(for: c)
    }

    func start() {
        RecvSessions.shared.sweep()          // half-received files older than a week go
        listener?.cancel()
        do {
            let l = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: Portal.port)!)
            l.service = NWListener.Service(name: Host.current().localizedName ?? "Mac", type: Portal.service)
            l.newConnectionHandler = { [weak self] c in self?.handle(c) }
            l.stateUpdateHandler = { [weak self] s in
                DispatchQueue.main.async {
                    switch s {
                    case .ready: self?.status = "Ready — waiting for your phone"
                    case .failed(let e):
                        // e.g. after sleep or a network change: start listening again by itself in a few seconds
                        self?.status = "Portal unavailable: \(e.localizedDescription) — retrying"
                        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self, weak l] in
                            guard let self, let l, self.listener === l else { return }
                            self.start()
                        }
                    default: break
                    }
                }
            }
            l.start(queue: .global()); listener = l
        } catch { status = "Portal unavailable: \(error.localizedDescription)" }
    }

    func regenerate() {
        let c = Portal.newCode()
        UserDefaults.standard.set(c, forKey: "portalCode")
        code = c; key = Portal.key(for: c)
    }

    /// Open connections right now (a cap keeps a flood of unauthenticated connections from piling up).
    private static let gate = NSLock()
    private static var open = 0

    private func handle(_ conn: NWConnection) {
        let key = self.key
        let room: Bool = Self.gate.withLock { guard Self.open < 32 else { return false }; Self.open += 1; return true }
        guard room else { conn.cancel(); return }
        // a connection that goes quiet for 20 s (phone left Wi-Fi or fell asleep mid-request) is closed, so it can't
        // hold one of the 32 places forever — before, enough of them locked every phone out until the app restarted
        let watch = Watchdog(conn, limit: 20)
        Task.detached {
            defer { watch.stop(); conn.cancel(); Self.gate.withLock { Self.open -= 1 } }
            do {
                try await conn.startAndWait()
                // the first frame: must decrypt with our key, be fresh (120 s) and never seen before (no replays)
                let first = try await conn.recvSealed()
                watch.touch()
                let hdr = try JSONDecoder().decode(PortalHeader.self, from: try Portal.open(first, key))
                guard abs(Date().timeIntervalSince1970 - hdr.ts) < 120 else { throw PortalError.expired }
                guard ReplayGuard.shared.firstUse(first.prefix(12)) else { throw PortalError.rejected }
                if hdr.kind == "list" || hdr.kind == "get" { try await Self.serveOutbox(hdr, conn, key, watch); return }
                if hdr.kind == "clipget" { try await Self.serveClipboard(hdr, conn, key); return }
                if hdr.kind == "watch" { try await Self.serveWatch(hdr, conn, key, watch); return }
                // a command from the phone island's Devices page ("lock", "awake-on", "awake-off")
                if hdr.kind == "cmd" {
                    let ok: Bool = await MainActor.run {
                        switch hdr.name {
                        case "lock": return (NSApp.delegate as? AppDelegate)?.lockScreen.lockWithAnimation() ?? MacActions.lock()   // lock popup first
                        case "awake-on": KeepAwake.shared.set(true); return true
                        case "awake-off": KeepAwake.shared.set(false); return true
                        case "edge-leave": EdgeLanding.shared.leave(); return true
                        // the phone's island / app paused or cancelled a file it is sending ("xfer-pause:<tid>")
                        // ("o12" = a file the Mac is sending to the phone; anything else = a file coming in from it)
                        case let n where n.hasPrefix("xfer-pause:"):
                            let tid = String(n.dropFirst(11))
                            if TransferHub.isOutgoingTid(tid) { TransferHub.shared.outgoingOp(tid, "pause", byPhone: true) } else { RecvSessions.shared.pause(tid, byPhone: true) }
                            return true
                        case let n where n.hasPrefix("xfer-cancel:"):
                            let tid = String(n.dropFirst(12))
                            if TransferHub.isOutgoingTid(tid) { TransferHub.shared.outgoingOp(tid, "cancel", byPhone: true) } else { RecvSessions.shared.cancel(tid, byPhone: true) }
                            return true
                        // the phone picked an arrival effect ("fx:rainbow:1764720000000"): take it if newer
                        case let n where n.hasPrefix("fx:"):
                            let parts = n.split(separator: ":")
                            if parts.count == 3, let at = Double(parts[2]) { Settings.shared.adoptFx(String(parts[1]), at: at) }
                            return true
                        // edge send: a photo is being dragged at the phone's edge ("edge-hover:0.42:right")
                        case let n where n.hasPrefix("edge-hover:"):
                            let parts = n.split(separator: ":")
                            let y = Double(parts.count > 1 ? String(parts[1]) : "") ?? 0.5
                            EdgeLanding.shared.hover(y: y.isFinite ? y : 0.5,          // "nan" would break the drawing
                                                     side: parts.count > 2 ? String(parts[2]) : "right", peek: true)
                            return true
                        default: return false
                        }
                    }
                    try await conn.sendFrame(Data((ok ? "OK" : "NO").utf8), key); return
                }
                // protocol v2: parallel lanes + resume (the phone sends a fingerprint); older phones use the plain way below
                if hdr.kind == "file", hdr.tid != nil { try await self.receiveV2(hdr, conn, key, watch); return }
                var text = Data(); var dest: URL?; var writer: FrameWriter?
                var hid: UUID?
                if hdr.kind == "file" {
                    try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
                    // a file bigger than the free space would only fail at the very end: say no straight away
                    guard hdr.size >= 0, hdr.size <= Safety.freeSpace(at: Self.folder) else {
                        try? await conn.sendFrame(Data("NOSPACE".utf8), key); throw PortalError.rejected
                    }
                    // everything (edge sends too) goes into the RokaConnect folder on the Desktop
                    dest = Self.unique(hdr.name, in: Self.folder); FileManager.default.createFile(atPath: dest!.path, contents: nil)
                    writer = FrameWriter(try FileHandle(forWritingTo: dest!), key: key)
                    // show it on the island while it arrives (↓ and a percentage)
                    let channel: TransferHub.Channel = hdr.platform == "android" ? .android : .iphone
                    let name = dest!.lastPathComponent, peer = hdr.from.isEmpty ? channel.rawValue : hdr.from
                    hid = await MainActor.run { TransferHub.shared.begin(.incoming, channel, peer: peer, title: name, file: dest, size: hdr.size) }
                } else { guard hdr.size <= 5_000_000 else { throw PortalError.badFrame } }
                var got: Int64 = 0, shown = 0.0, shownAt = Date.distantPast
                do {
                    while got < hdr.size {
                        let body = try await conn.recvSealed()
                        watch.touch()
                        got += Int64(body.count - 28)
                        if got > hdr.size { throw PortalError.badFrame }
                        if let writer { try writer.add(body) } else { text.append(try Portal.open(body, key)) }
                        let p = Double(got) / Double(max(hdr.size, 1))
                        // every 1 % or every half second (a 50 GB file moves 1 % only every ~15 s), so the speed stays live
                        if let hid, p - shown >= 0.01 || got == hdr.size || Date().timeIntervalSince(shownAt) > 0.5 {
                            shown = p; shownAt = Date(); await MainActor.run { TransferHub.shared.progress(hid, p) }
                        }
                    }
                    try writer?.finish()
                    if let dest { Safety.quarantine(dest, from: hdr.from.isEmpty ? "phone" : hdr.from) }   // Gatekeeper-checked like a download
                } catch {
                    writer?.cancel()
                    if let dest { try? FileManager.default.removeItem(at: dest) }        // no half files left behind
                    if let hid { await MainActor.run { TransferHub.shared.finish(hid, error: "Interrupted") } }
                    throw error
                }
                try await conn.sendFrame(Data("OK".utf8), key)
                await MainActor.run { self.received(hdr, file: dest, text: text, transfer: hid) }
            } catch { /* wrong code, expired or dropped connection: ignore */ }
        }
    }

    /// One lane of a v2 file (see RecvSessions.swift): saves its pieces; the lane that sees the file complete finishes it.
    private func receiveV2(_ hdr: PortalHeader, _ conn: NWConnection, _ key: SymmetricKey, _ watch: Watchdog) async throws {
        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        let s: RecvSession
        do { s = try RecvSessions.shared.attach(hdr) }
        catch RecvError.noSpace { try? await conn.sendFrame(Data("NOSPACE".utf8), key); throw PortalError.rejected }
        catch { throw PortalError.rejected }
        let (laneID, first) = s.addLane(conn)
        defer { if s.removeLane(laneID) == 0 { RecvSessions.shared.laneGone(s) } }
        let channel: TransferHub.Channel = hdr.platform == "android" ? .android : .iphone
        let peer = hdr.from.isEmpty ? channel.rawValue : hdr.from
        if first {
            // a new run: show it on the island (a resumed one wakes the same entry up)
            await MainActor.run {
                if let h = s.hub, TransferHub.shared.transfer(h) != nil {
                    TransferHub.shared.update(h) { $0.state = .active; $0.note = "" }
                } else {
                    s.claimHub(TransferHub.shared.begin(.incoming, channel, peer: peer, title: s.name, size: hdr.size, tid: s.tid))
                    TransferHub.shared.progress(s.hub!, s.progress, rate: 0)
                }
            }
        }
        try await conn.sendFrame(try JSONSerialization.data(withJSONObject: ["have": s.haveBase64(), "chunk": Portal.chunk, "done": s.haveCount]), key)
        let writer = LaneWriter(s, key: key)
        do {
            while true {
                let body = try await conn.recvSealed()
                watch.touch()
                if body.count == 36 {                                  // 8 bytes sealed = "this lane has no more pieces"
                    let m = try Portal.open(body, key)
                    guard m.count == 8, m.allSatisfy({ $0 == 0xFF }) else { throw PortalError.badFrame }
                    break
                }
                try writer.add(body)
                s.reportProgress()
            }
            try writer.finish()
        } catch { writer.cancel(); s.persist(); throw error }
        // wait for the other lanes' last pieces, then one lane finishes the file
        var waited = 0
        while !s.complete, !s.stopped, waited < 2400 { try await Task.sleep(nanoseconds: 50_000_000); waited += 1; watch.touch() }
        guard s.complete, !s.isCancelled else { try? await conn.sendFrame(Data("NO".utf8), key); throw PortalError.rejected }
        if s.beginFinalize() {
            do {
                s.closeFile()
                let dest = Self.unique(s.name, in: Self.folder)
                try FileManager.default.moveItem(at: s.partURL, to: dest)
                try? FileManager.default.removeItem(at: s.metaURL)
                Safety.quarantine(dest, from: hdr.from.isEmpty ? "phone" : hdr.from)         // Gatekeeper-checked like a download
                RecvSessions.shared.remove(s)
                s.endFinalize(ok: true)
                transferLog.notice("received \(s.name, privacy: .public) \(Double(s.size) / 1_048_576, format: .fixed(precision: 1)) MB")
                await MainActor.run { self.received(s.header, file: dest, text: Data(), transfer: s.hub) }
            } catch {
                s.endFinalize(ok: false)
                if let h = s.hub { await MainActor.run { TransferHub.shared.finish(h, error: "Couldn't save") } }
                throw error
            }
        } else {
            while !s.finalState.done, !s.finalState.failed { try await Task.sleep(nanoseconds: 30_000_000) }
            guard s.finalState.done else { throw PortalError.rejected }
        }
        try await conn.sendFrame(Data("OK".utf8), key)
    }

    /// Phone asks what the Mac offers ("list") or downloads one item ("get", name = index).
    /// Reply for get: JSON {name,size} frame, then the file in chunks.
    private static func serveOutbox(_ hdr: PortalHeader, _ conn: NWConnection, _ key: SymmetricKey, _ watch: Watchdog) async throws {
        let phone = hdr.from.isEmpty ? "Phone" : hdr.from
        let offered: [(id: Int, url: URL, to: String?, edge: Double?)] = await MainActor.run {
            let hub = TransferHub.shared
            hub.phoneCheckedIn(phone, platform: hdr.platform ?? "ios", battery: hdr.battery, charging: hdr.charging, side: hdr.side, fx: hdr.fx, fxAt: hdr.fxAt)
            return hub.outbox.compactMap { u in
                guard let id = hub.outboxIDs[u] else { return nil }
                let to = hub.outboxTargets[u]
                return (to == nil || to == phone) ? (id, u, to, hub.outboxEdge[u]) : nil
            }
        }
        if hdr.kind == "list" {
            let items = offered.map { o -> [String: Any] in
                var d: [String: Any] = ["id": o.id, "name": o.url.lastPathComponent, "size": TransferHub.size(o.url), "direct": o.to != nil]
                if let e = o.edge { d["edge"] = e }          // edge send: the phone shows it coming in at this height
                return d
            }
            // a clipboard the Mac sent to the phone (menu bar → Send Clipboard to Phone) rides along
            var reply: [String: Any] = ["mac": Host.current().localizedName ?? "Mac", "files": items]
            if let clip = await MainActor.run(body: { TransferHub.shared.takePendingClip() }) { reply["clip"] = clip }
            if await MainActor.run(body: { TransferHub.shared.takeRing(phone) }) { reply["ring"] = true }      // "Ring phone"
            // this Mac's battery and Keep-awake state, for the phone island's Devices page
            let mac: (Int, Bool, Bool)? = await MainActor.run {
                guard let p = (NSApp.delegate as? AppDelegate)?.power else { return nil }
                return (p.level, p.charging, KeepAwake.shared.on)
            }
            if let mac { reply["macBattery"] = mac.0; reply["macCharging"] = mac.1; reply["macAwake"] = mac.2 }
            // the Mac's arrival effect and when it was picked: the phone takes it if it's newer
            let fx: (String, Double) = await MainActor.run { (Settings.shared.fx, Settings.shared.fxAt) }
            reply["fx"] = fx.0; reply["fxAt"] = fx.1
            // the USB cable's real speed (Mb/s), so the phone can say "USB 2 cable" or "USB 3 cable"
            if let mbps = AOALink.phoneCableMbps() { reply["cable"] = mbps }
            try await conn.sendFrame(try JSONSerialization.data(withJSONObject: reply), key)
            return
        }
        guard let want = Int(hdr.name), let item = offered.first(where: { $0.id == want }),
              let fh = try? FileHandle(forReadingFrom: item.url) else {
            try await conn.sendFrame(Data("{\"error\":\"gone\"}".utf8), key); return
        }
        defer { try? fh.close() }
        let file = item.url, size = TransferHub.size(file)
        // the phone already has the start of it (paused or cut off before): send only the rest
        var start = max(0, hdr.offset ?? 0)
        if start > size { start = 0 }
        if start > 0 { do { try fh.seek(toOffset: UInt64(start)) } catch { start = 0; try? fh.seek(toOffset: 0) } }
        let tid = "o\(item.id)"
        try await conn.sendFrame(try JSONSerialization.data(withJSONObject: ["name": file.lastPathComponent, "size": size, "offset": start, "tid": tid]), key)
        let channel: TransferHub.Channel = hdr.platform == "android" ? .android : .iphone
        let peer = hdr.from.isEmpty ? channel.rawValue : hdr.from
        // only the Android app can pause and resume (it sends "offset"); a resumed download wakes its earlier record up
        let controllable = hdr.platform == "android"
        let hid: UUID = await MainActor.run {
            let hub = TransferHub.shared
            if controllable {
                hub.outConns[tid] = conn; hub.outFiles[tid] = file
                if let t = hub.outgoing(tid), t.state == .paused || t.state == .waiting || t.state == .active {
                    hub.update(t.id) { $0.state = .active; $0.note = "" }
                    return t.id
                }
            }
            return hub.begin(.outgoing, channel, peer: peer, title: file.lastPathComponent, file: file, size: size,
                             animate: item.edge == nil && start == 0, tid: controllable ? tid : nil)
        }
        let started = Date()
        do {
            var shown = 0.0, shownAt = Date.distantPast
            try await conn.streamFile(fh, key: key) { sent in
                watch.touch()
                let p = size > 0 ? Double(start + sent) / Double(size) : 1
                if p - shown >= 0.01 || p >= 1 || Date().timeIntervalSince(shownAt) > 0.5 {
                    shown = p; shownAt = Date()
                    // speed of this run only (a resumed one starts part-way, so the percentage can't tell it)
                    let secs = Date().timeIntervalSince(started)
                    let rate: Double? = secs > 0.4 ? Double(sent) / 1_048_576 / secs : nil
                    DispatchQueue.main.async {
                        guard TransferHub.shared.transfer(hid)?.state == .active || TransferHub.shared.transfer(hid)?.state == .waiting else { return }
                        TransferHub.shared.progress(hid, p, rate: rate)
                    }
                }
            }
            _ = try? await conn.recvFrame(key)   // phone's "OK"
            let secs = Date().timeIntervalSince(started), mb = Double(size - start) / 1_048_576
            transferLog.notice("sent \(file.lastPathComponent, privacy: .public) \(mb, format: .fixed(precision: 1)) MB in \(secs, format: .fixed(precision: 2)) s = \(mb / max(secs, 0.001), format: .fixed(precision: 1)) MB/s")
            await MainActor.run {
                TransferHub.shared.outConns[tid] = nil; TransferHub.shared.outFiles[tid] = nil
                TransferHub.shared.update(hid) { $0.state = .done; $0.progress = 1; $0.note = "" }
                if item.to != nil { TransferHub.shared.removeFromOutbox(file) }   // direct sends are delivered once
            }
        } catch {
            await MainActor.run {
                let hub = TransferHub.shared
                if hub.outConns[tid] === conn { hub.outConns[tid] = nil }
                guard let t = hub.transfer(hid), t.state == .active || t.state == .waiting else { return }   // paused / cancelled on purpose
                // the Android app keeps what arrived and continues later; others start over
                if controllable { hub.update(hid) { $0.state = .paused; $0.note = "Interrupted" } }
                else { hub.finish(hid, error: "Download interrupted") }
            }
            throw error
        }
    }

    /// The phone's live line: kept open, a ping every 8 s (so both ends notice a dead line); EdgeWatch pushes the rest.
    private static func serveWatch(_ hdr: PortalHeader, _ conn: NWConnection, _ key: SymmetricKey, _ watch: Watchdog) async throws {
        await MainActor.run { TransferHub.shared.phoneCheckedIn(hdr.from.isEmpty ? "Phone" : hdr.from, platform: hdr.platform ?? "ios",
                                                                battery: hdr.battery, charging: hdr.charging, side: hdr.side, fx: hdr.fx, fxAt: hdr.fxAt) }
        let id = EdgeWatch.shared.add(conn, key)
        defer { EdgeWatch.shared.remove(id) }
        let phone = hdr.from.isEmpty ? "Phone" : hdr.from
        while true {
            try await conn.sendFrame(Data(#"{"e":"ping"}"#.utf8), key)
            watch.touch()
            await MainActor.run { TransferHub.shared.phoneAlive(phone) }      // line still up → still linked
            try await Task.sleep(nanoseconds: 8_000_000_000)
        }
    }

    /// Phone asks for the Mac's clipboard (island → "From Mac"): reply with the text.
    private static func serveClipboard(_ hdr: PortalHeader, _ conn: NWConnection, _ key: SymmetricKey) async throws {
        let text: String = await MainActor.run {
            TransferHub.shared.phoneCheckedIn(hdr.from.isEmpty ? "Phone" : hdr.from, platform: hdr.platform ?? "ios", battery: hdr.battery, charging: hdr.charging, side: hdr.side, fx: hdr.fx, fxAt: hdr.fxAt)
            let t = Safety.clipboardIsPrivate() ? "" : (NSPasteboard.general.string(forType: .string) ?? "")   // never hand out passwords
            let id = TransferHub.shared.begin(.outgoing, hdr.platform == "android" ? .android : .iphone, peer: hdr.from.isEmpty ? "Phone" : hdr.from, title: "Clipboard")
            TransferHub.shared.update(id) { $0.state = .done; $0.progress = 1 }
            return t
        }
        try await conn.sendFrame(Data(String(text.prefix(1_000_000)).utf8), key)
    }

    private static func unique(_ name: String, in dir: URL = folder) -> URL {
        // only a plain name: no folders, no control characters, not hidden (a leading "."), not too long
        var clean = String((name as NSString).lastPathComponent.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
        while clean.hasPrefix(".") { clean.removeFirst() }
        if clean.utf8.count > 200 {
            let ext = (clean as NSString).pathExtension.prefix(12)
            clean = String((clean as NSString).deletingPathExtension.prefix(150)) + (ext.isEmpty ? "" : "." + ext)
        }
        let safe = clean.trimmingCharacters(in: .whitespaces).isEmpty ? "file" : clean
        var url = dir.appendingPathComponent(safe); var i = 1
        let base = (safe as NSString).deletingPathExtension, ext = (safe as NSString).pathExtension
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent(ext.isEmpty ? "\(base) \(i)" : "\(base) \(i).\(ext)"); i += 1
        }
        return url
    }

    static func landingStyle(_ fromPhone: String) -> String {
        Settings.shared.portalEffects ? Settings.shared.portalStyle : "fade"
    }

    @MainActor private func received(_ h: PortalHeader, file: URL?, text: Data, transfer: UUID? = nil) {
        // automatic clipboard sync from the phone: just set the clipboard, quietly
        if file == nil, h.name == "auto-clipboard" {
            let s = String(decoding: text, as: UTF8.self)
            TransferHub.shared.lastFromPhone = s
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s, forType: .string)
            return
        }
        // a manual send also must not bounce back to the phone
        if file == nil { TransferHub.shared.lastFromPhone = String(decoding: text, as: UTF8.self) }
        // edge send: the photo slides in from the screen edge instead of the portal
        if let edge = h.edge, let file {
            if let transfer { TransferHub.shared.finish(transfer, files: [file], land: false) }
            lastReceived = file.lastPathComponent
            // the chosen effect (synced with the phone): Portal comes out of the edge ring; the others fly in from the edge
            if Settings.shared.fx == "portal" { EdgeLanding.shared.arrive(file, y: edge, side: h.side ?? "right") }
            else {
                EdgeLanding.shared.leave()
                landing.land(file: file, style: Self.landingStyle(""), label: "In RokaConnect", from: h.from, edge: (h.side ?? "right", edge))
            }
            return
        }
        if let transfer, let file { TransferHub.shared.finish(transfer, files: [file]) }     // the hub plays the arrival animation
        else {
            TransferHub.shared.recordReceived(h.platform == "android" ? .android : .iphone,
                                              peer: h.from.isEmpty ? (h.platform == "android" ? "Android" : "iPhone") : h.from,
                                              title: file?.lastPathComponent ?? "Clipboard", file: file)
        }
        if let file {
            lastReceived = file.lastPathComponent
            if transfer == nil { landing.land(file: file, style: Self.landingStyle(h.transition), label: file.lastPathComponent, from: h.from) }
        } else {
            let s = String(decoding: text, as: UTF8.self)
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s, forType: .string)
            lastReceived = "Clipboard"
            landing.land(file: nil, style: Self.landingStyle(h.transition), label: "Clipboard copied", from: h.from)
        }
    }
}

/// Decrypts and saves incoming frames on its own thread, so the network never waits for the disk.
final class FrameWriter {
    private let fh: FileHandle, key: SymmetricKey
    private let queue = DispatchQueue(label: "rokaconnect.portal.write", qos: .userInitiated)
    private let window = DispatchSemaphore(value: 8)            // at most 8 MB waiting in memory
    private let lock = NSLock(); private var failure: Error?
    init(_ fh: FileHandle, key: SymmetricKey) { self.fh = fh; self.key = key }
    private func failed() -> Error? { lock.lock(); defer { lock.unlock() }; return failure }
    func add(_ body: Data) throws {
        if let e = failed() { throw e }
        window.wait()
        queue.async { [self] in
            defer { window.signal() }
            guard failed() == nil else { return }
            do { try fh.write(contentsOf: try Portal.open(body, key)) }
            catch { lock.lock(); failure = error; lock.unlock() }
        }
    }
    func finish() throws { queue.sync {}; try? fh.close(); if let e = failed() { throw e } }
    func cancel() { queue.sync {}; try? fh.close() }
}

// MARK: landing animation

struct FlightView: View, Animatable {
    var t: Double
    var style: String
    var image: NSImage
    var label: String
    var start: CGPoint, ctrl: CGPoint, end: CGPoint
    var animatableData: Double { get { t } set { t = newValue } }

    func pt(_ u: Double) -> CGPoint {
        let a = (1 - u) * (1 - u), b = 2 * (1 - u) * u, c = u * u
        return CGPoint(x: a * start.x + b * ctrl.x + c * end.x, y: a * start.y + b * ctrl.y + c * end.y)
    }
    var body: some View {
        let p = pt(t)
        ZStack {
            if style == "rainbow" {
                Path { path in
                    path.move(to: start)
                    var u = 0.0; while u <= t { path.addLine(to: pt(u)); u += 0.02 }
                    path.addLine(to: p)
                }
                .stroke(LinearGradient(colors: [.red, .orange, .yellow, .green, .blue, .purple], startPoint: .top, endPoint: .bottom),
                        style: StrokeStyle(lineWidth: 16, lineCap: .round, lineJoin: .round))
                .opacity(1 - max(0, (t - 0.8) * 4))
            }
            if style == "volcano" {
                ForEach(0..<28, id: \.self) { i in
                    let ang = Double(i) / 28 * 2 * .pi, r = (40 + Double(i % 5) * 28) * t
                    Circle().fill([Color.red, .orange, .yellow][i % 3])
                        .frame(width: 10 + CGFloat(i % 4) * 4)
                        .position(x: p.x + cos(ang) * r, y: p.y + sin(ang) * r - 30 * t)
                        .opacity(max(0, 1 - t) * 0.9)
                }
            }
            if style == "plane" && t < 0.8 {
                Image(systemName: "paperplane.fill").font(.system(size: 54)).foregroundStyle(.white)
                    .shadow(radius: 8).rotationEffect(.degrees(-20 + 50 * t)).position(p)
            } else {
                VStack(spacing: 6) {
                    Image(nsImage: image).resizable().scaledToFill().frame(width: 150, height: 150)
                        .clipShape(RoundedRectangle(cornerRadius: 22)).shadow(radius: 16)
                    Text(label).font(.caption.bold()).foregroundStyle(.white).shadow(radius: 4).lineLimit(1).frame(maxWidth: 170)
                }
                .scaleEffect(style == "plane" ? min(1, 0.5 + (t - 0.8) * 5) : 0.6 + 0.4 * t)
                .position(p)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: portal arrival (files coming in)

/// Receiving: a portal spins open just under the notch, the file grows out of it and drops towards you,
/// then the portal closes and the card fades. Timeline (2.2 s): 0–18% open · 18–60% file out · 62–80% close · 85–100% fade.
struct PortalArrivalView: View, Animatable {
    var t: Double
    let image: NSImage, label: String
    let center: CGPoint, landY: CGFloat
    var animatableData: Double { get { t } set { t = newValue } }

    static func seg(_ t: Double, _ a: Double, _ b: Double) -> Double { min(max((t - a) / (b - a), 0), 1) }
    static func easeOut(_ x: Double) -> Double { 1 - pow(1 - x, 3) }
    static func back(_ x: Double) -> Double { let c1 = 1.70158, c3 = c1 + 1; return 1 + c3 * pow(x - 1, 3) + c1 * pow(x - 1, 2) }  // overshoots, then settles

    var body: some View {
        let open = Self.back(Self.seg(t, 0, 0.18)) * (1 - Self.easeOut(Self.seg(t, 0.62, 0.8)))
        let out = Self.back(Self.seg(t, 0.18, 0.6))
        let fade = 1 - Self.seg(t, 0.85, 1)
        ZStack {
            PortalRing(spin: t * 540)
                .frame(width: 260, height: 260)
                .scaleEffect(max(0.001, open)).opacity(min(1, max(0, open)))
                .position(center)
            VStack(spacing: 8) {
                Image(nsImage: image).resizable().scaledToFill().frame(width: 150, height: 150)
                    .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous).stroke(Brand.gradient, lineWidth: 1.5))
                    .shadow(color: Brand.coral.opacity(0.45), radius: 22)
                Text(label).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white).lineLimit(1).frame(maxWidth: 190)
                    .padding(.horizontal, 10).padding(.vertical, 4).background(Capsule().fill(Color.black.opacity(0.55)))
                    .opacity(Self.seg(t, 0.5, 0.62))
            }
            .scaleEffect(0.05 + 0.95 * out)
            .rotationEffect(.degrees(-25 * (1 - out)))
            .position(x: center.x, y: center.y + (landY - center.y) * out)
            .opacity(t < 0.18 ? 0 : fade)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The portal itself: soft glow, a spinning orange→pink ring, two inner rings turning the other way, orbiting sparks.
struct PortalRing: View {
    let spin: Double
    var body: some View {
        Canvas { ctx, size in
            let c = CGPoint(x: size.width / 2, y: size.height / 2), r = min(size.width, size.height) / 2
            func circle(_ rr: CGFloat) -> Path { Path(ellipseIn: CGRect(x: c.x - rr, y: c.y - rr, width: rr * 2, height: rr * 2)) }
            let ringColors = Gradient(colors: [Brand.orange, Brand.coral, Brand.pink, Brand.coral, Brand.orange])
            ctx.fill(circle(r), with: .radialGradient(Gradient(colors: [Brand.coral.opacity(0.45), .clear]), center: c, startRadius: 0, endRadius: r))
            ctx.fill(circle(r * 0.62), with: .color(Color(red: 0.045, green: 0.03, blue: 0.025)))
            ctx.fill(circle(r * 0.6), with: .radialGradient(Gradient(colors: [Brand.pink.opacity(0.35), .clear]), center: c, startRadius: 0, endRadius: r * 0.6))
            func turned(_ deg: Double, _ draw: (inout GraphicsContext) -> Void) {
                var g = ctx; g.translateBy(x: c.x, y: c.y); g.rotate(by: .degrees(deg)); g.translateBy(x: -c.x, y: -c.y); draw(&g)
            }
            turned(spin) { $0.stroke(circle(r * 0.66), with: .conicGradient(ringColors, center: c), lineWidth: r * 0.09) }
            turned(-spin * 1.4) { g in
                var a = Path(); a.addArc(center: c, radius: r * 0.5, startAngle: .degrees(20), endAngle: .degrees(270), clockwise: false)
                g.stroke(a, with: .conicGradient(ringColors, center: c), style: StrokeStyle(lineWidth: r * 0.035, lineCap: .round))
            }
            turned(spin * 2) { g in
                var a = Path(); a.addArc(center: c, radius: r * 0.34, startAngle: .degrees(200), endAngle: .degrees(40), clockwise: false)
                g.opacity = 0.55
                g.stroke(a, with: .conicGradient(ringColors, center: c), style: StrokeStyle(lineWidth: r * 0.025, lineCap: .round))
            }
            for i in 0..<12 {                                            // sparks
                let ang = (spin * 1.2 + Double(i) * 30) * .pi / 180
                let rr = r * (0.78 + 0.08 * sin(Double(i) * 1.7 + spin / 40))
                let dot: Color = i % 3 == 0 ? Brand.cream : (i % 2 == 0 ? Brand.orange : Brand.pink)
                let sz = r * (0.018 + 0.012 * CGFloat(i % 3))
                let p = CGPoint(x: c.x + rr * cos(ang), y: c.y + rr * sin(ang))
                ctx.fill(Path(ellipseIn: CGRect(x: p.x - sz, y: p.y - sz, width: sz * 2, height: sz * 2)),
                         with: .color(dot.opacity(0.5 + 0.5 * abs(sin(Double(i) + spin / 60)))))
            }
        }
    }
}

struct PortalArrivalRoot: View {
    let image: NSImage, label: String, center: CGPoint, landY: CGFloat
    @State private var t = 0.0
    var body: some View {
        PortalArrivalView(t: t, image: image, label: label, center: center, landY: landY)
            .onAppear {
                withAnimation(.linear(duration: 2.2)) { t = 1 }
                // a soft tap on the trackpad as the file lands
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) { NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now) }
            }
    }
}

struct LandingRoot: View {
    let style: String, image: NSImage, label: String
    let start: CGPoint, ctrl: CGPoint, end: CGPoint
    @State private var t = 0.0
    @State private var fade = 1.0
    var body: some View {
        FlightView(t: t, style: style, image: image, label: label, start: start, ctrl: ctrl, end: end)
            .opacity(fade)
            .onAppear {
                withAnimation(.timingCurve(0.2, 0.8, 0.3, 1, duration: 1.2)) { t = 1 }
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.2) { withAnimation(.easeOut(duration: 0.5)) { fade = 0 } }
            }
    }
}

struct LaunchRoot: View {
    let image: NSImage, label: String
    let start: CGPoint, ctrl: CGPoint, end: CGPoint
    @State private var t = 0.0
    var body: some View {
        LaunchFlight(t: t, image: image, label: label, start: start, ctrl: ctrl, end: end)
            .onAppear { withAnimation(.timingCurve(0.5, 0, 0.75, 0.3, duration: 0.9)) { t = 1 } }
    }
}

/// Sending: the item lifts off, arcs up and shrinks into the notch.
struct LaunchFlight: View, Animatable {
    var t: Double
    let image: NSImage, label: String
    let start: CGPoint, ctrl: CGPoint, end: CGPoint
    var animatableData: Double { get { t } set { t = newValue } }
    var body: some View {
        let a = (1 - t) * (1 - t), b = 2 * (1 - t) * t, c = t * t
        let p = CGPoint(x: a * start.x + b * ctrl.x + c * end.x, y: a * start.y + b * ctrl.y + c * end.y)
        VStack(spacing: 6) {
            Image(nsImage: image).resizable().scaledToFill().frame(width: 130, height: 130)
                .clipShape(RoundedRectangle(cornerRadius: 22)).shadow(radius: 14)
            Text(label).font(.caption.bold()).foregroundStyle(.white).shadow(radius: 4).lineLimit(1).frame(maxWidth: 160)
                .opacity(max(0, 1 - t * 2))
        }
        .scaleEffect(max(0.05, 1 - 0.95 * t))
        .opacity(t > 0.9 ? (1 - t) * 10 : 1)
        .position(p)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

final class PortalLanding {
    private var panel: NSPanel?

    /// Outgoing transfer: the file flies from the pointer up into the notch.
    func launch(file: URL?, label: String) {
        let mouse = NSEvent.mouseLocation
        let sc = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main!
        let start = CGPoint(x: min(max(mouse.x - sc.frame.minX, 120), sc.frame.width - 120),
                            y: min(max(sc.frame.maxY - mouse.y, 200), sc.frame.height - 160))
        let end = CGPoint(x: sc.frame.width / 2, y: 14)
        let ctrl = CGPoint(x: (start.x + end.x) / 2, y: max(start.y, 260) + 40)
        Self.thumbnail(file) { img in
            DispatchQueue.main.async {
                self.panel?.orderOut(nil)
                let p = NSPanel(contentRect: sc.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = false
                p.ignoresMouseEvents = true; p.level = .screenSaver
                p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
                p.contentView = NSHostingView(rootView: LaunchRoot(image: img, label: label, start: start, ctrl: ctrl, end: end))
                p.setFrame(sc.frame, display: true); p.orderFrontRegardless()
                self.panel = p
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { if self.panel === p { p.orderOut(nil) } }
            }
        }
    }
    /// [edge]: the file came through the screen edge (the phone's side, at the phone's height): the effect starts
    /// just beyond that edge and lands a little inside it, instead of near the pointer.
    func land(file: URL?, style: String, label: String, from: String, edge: (side: String, y: Double)? = nil) {
        let mouse = NSEvent.mouseLocation
        let sc = edge != nil ? (NSScreen.main ?? NSScreen.screens[0]) : (NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main!)
        var end = CGPoint(x: min(max(mouse.x - sc.frame.minX, 160), sc.frame.width - 160),
                          y: min(max(sc.frame.maxY - mouse.y, 160), sc.frame.height - 160))
        var (start, ctrl): (CGPoint, CGPoint) = style == "fade" ? (end, end) : style == "volcano"
            ? (CGPoint(x: end.x, y: sc.frame.height + 120), CGPoint(x: end.x - 120, y: end.y + 200))
            : (CGPoint(x: -120, y: end.y + 160), CGPoint(x: end.x * 0.4, y: end.y - 280))
        if let edge {
            let right = edge.side != "left"
            let y = sc.frame.height * (0.12 + 0.76 * min(max(edge.y, 0), 1))           // same height mapping as EdgeLanding
            end = CGPoint(x: right ? sc.frame.width - 240 : 240, y: y)
            start = style == "fade" ? end : CGPoint(x: right ? sc.frame.width + 140 : -140, y: y)
            ctrl = style == "fade" ? end : CGPoint(x: (start.x + end.x) / 2, y: y - (style == "volcano" ? -220 : 200))
        }
        Self.thumbnail(file) { img in
            DispatchQueue.main.async {
                self.panel?.orderOut(nil)
                let p = NSPanel(contentRect: sc.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = false
                p.ignoresMouseEvents = true; p.level = .screenSaver
                p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
                if style == "portal" {
                    // the portal opens under the notch of the screen the island is on
                    let main = NSScreen.main ?? sc
                    p.setFrame(main.frame, display: false)
                    p.contentView = NSHostingView(rootView: PortalArrivalRoot(image: img, label: label,
                        center: CGPoint(x: main.frame.width / 2, y: 175), landY: main.frame.height * 0.46))
                    p.orderFrontRegardless(); self.panel = p
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) { if self.panel === p { p.orderOut(nil) } }
                    return
                }
                p.contentView = NSHostingView(rootView: LandingRoot(style: style, image: img, label: label, start: start, ctrl: ctrl, end: end))
                p.setFrame(sc.frame, display: true); p.orderFrontRegardless()
                self.panel = p
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { if self.panel === p { p.orderOut(nil) } }
            }
        }
    }

    /// A small picture for the fly / portal animation. Decides by file type FIRST and never loads a big file:
    /// it used to open every file as an image, so a 50 GB video was read whole into memory on the main thread —
    /// the Mac hung on the spinning cursor and then crashed. Runs off the main thread; `done` may come on any thread.
    static func thumbnail(_ file: URL?, _ done: @escaping (NSImage) -> Void) {
        guard let file else { done(NSImage(systemSymbolName: "doc.on.clipboard.fill", accessibilityDescription: nil) ?? NSImage()); return }
        DispatchQueue.global(qos: .userInitiated).async {
            let ext = file.pathExtension.lowercased()
            let size = TransferHub.size(file)
            if ["jpg", "jpeg", "png", "heic", "gif", "tiff", "webp"].contains(ext), size < 100 * 1024 * 1024,   // pictures up to 100 MB
               let img = NSImage(contentsOf: file), img.isValid { done(img); return }
            if ["mov", "mp4", "m4v"].contains(ext) {                       // a video's first frame (reads only what it needs)
                let g = AVAssetImageGenerator(asset: AVURLAsset(url: file)); g.appliesPreferredTrackTransform = true
                g.maximumSize = CGSize(width: 400, height: 400)
                if let cg = try? g.copyCGImage(at: .zero, actualTime: nil) { done(NSImage(cgImage: cg, size: .zero)); return }
            }
            done(NSWorkspace.shared.icon(forFile: file.path))
        }
    }
}

struct PortalSection: View {
    @ObservedObject var p: PortalReceiver
    @ObservedObject var s = Settings.shared
    /// rokaconnect://pair?c=CODE&h=IP&p=PORT&n=NAME — the phone app pairs and remembers where the Mac is.
    static func pairingQR(_ code: String) -> NSImage? {
        var c = URLComponents(); c.scheme = "rokaconnect"; c.host = "pair"
        c.queryItems = [URLQueryItem(name: "c", value: code), URLQueryItem(name: "p", value: String(Portal.port)),
                        URLQueryItem(name: "n", value: Host.current().localizedName ?? "Mac")]
        if let ip = Pairing.lanIPv4() { c.queryItems?.append(URLQueryItem(name: "h", value: ip)) }
        return c.url.flatMap { Pairing.qrImage($0.absoluteString) }
    }

    static let effects: [(id: String, name: String, sub: String, icon: String, colors: [Color])] = [
        ("portal", "Portal", "Opens under the notch", "circle.dashed", [Brand.orange, Brand.pink]),
        ("rainbow", "Rainbow", "A band of light", "rainbow", [.red, .orange, .yellow, .green, .blue, .purple]),
        ("plane", "Paper Plane", "Folded and flown", "paperplane.fill", [Color(white: 0.85), Color(white: 0.55)]),
        ("volcano", "Volcano", "Into the fire", "flame.fill", [.orange, .red]),
        ("classic", "Classic", "A simple glide", "arrow.right", [Color(red: 0.4, green: 0.6, blue: 1), Color(red: 0.6, green: 0.4, blue: 1)]),
    ]
    var body: some View {
        USBSection()
        ShareHubSection()
        SectionLabel("Pair your phone")
        Card {
            HStack(alignment: .top, spacing: 14) {
                if let qr = Self.pairingQR(p.code) {
                    Image(nsImage: qr).interpolation(.none).resizable().frame(width: 112, height: 112)
                        .padding(7).background(RoundedRectangle(cornerRadius: 12).fill(.white))
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Pairing code").font(.system(size: 12.5, weight: .medium))
                    Text(Portal.pretty(p.code)).font(.system(size: 20, weight: .semibold, design: .monospaced)).textSelection(.enabled)
                    Text("Scan with the Rokaconnect phone app (or the phone camera) to pair instantly, or type the code.")
                        .font(.system(size: 10.5)).opacity(0.6).fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                Button("New code") { p.regenerate() }.buttonStyle(.plain).foregroundStyle(Brand.accent)
                Spacer()
                Button("Open received files") {
                    try? FileManager.default.createDirectory(at: PortalReceiver.folder, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(PortalReceiver.folder)
                }.buttonStyle(.plain).foregroundStyle(Brand.accent)
            }
        }
        Caption(p.status + (p.lastReceived.isEmpty ? "" : " · Last received: \(p.lastReceived)"))
        SectionLabel("Effect")
        Card { ToggleRow(title: "Effects", on: $s.portalEffects) }
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
            ForEach(Self.effects, id: \.id) { e in
                Button { s.portalStyle = e.id } label: {
                    ZStack(alignment: .bottomLeading) {
                        RoundedRectangle(cornerRadius: 12).fill(LinearGradient(colors: [Color(white: 0.08), Color(white: 0.16)], startPoint: .top, endPoint: .bottom))
                        Image(systemName: e.icon).font(.system(size: 34))
                            .foregroundStyle(LinearGradient(colors: e.colors, startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(e.name).font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
                            Text(e.sub).font(.system(size: 10)).foregroundStyle(.white.opacity(0.6))
                        }.padding(10)
                        if s.portalStyle == e.id {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.white, Brand.accent).font(.system(size: 16))
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).padding(8)
                        }
                    }
                    .frame(height: 110)
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(s.portalStyle == e.id ? Brand.accent : Color.white.opacity(0.08), lineWidth: s.portalStyle == e.id ? 2 : 1))
                    .opacity(s.portalEffects ? 1 : 0.4)
                }
                .buttonStyle(.plain)
                .disabled(!s.portalEffects)
            }
        }
        Caption("How files from your phone arrive on this Mac. With Effects off, they simply fade in.")
        TransferHistory()
    }
}
