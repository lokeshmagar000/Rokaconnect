import Foundation
import AppKit
import SwiftUI
import Network

/// Portal hub: one place for everything sent or received with the Rokaconnect phone app and Android Quick Share.
final class TransferHub: ObservableObject {
    static let shared = TransferHub()

    enum Channel: String { case android = "Android", iphone = "iPhone", web = "Browser" }
    enum Direction { case incoming, outgoing }
    enum State: Equatable { case waiting, active, paused, done, failed(String), declined }

    struct Transfer: Identifiable {
        let id = UUID()
        let direction: Direction
        let channel: Channel
        var peer: String
        var title: String
        var progress: Double = 0
        var state: State = .active
        var files: [URL] = []
        let date = Date()
        /// Size of the whole transfer in bytes (0 = not known), and its live speed in MB/s while it moves.
        var total: Int64 = 0
        var rate: Double = 0
        var movingSince: Date?
        /// Fingerprint of a file coming in with pause / resume / cancel (nil = this transfer can't be controlled).
        var tid: String?
        /// Why it is paused or waiting ("Paused", "Interrupted…"), shown instead of the speed.
        var note = ""
        /// "34.6 MB/s" while moving, "" when not known yet.
        var rateText: String { rate > 0 ? String(format: rate >= 100 ? "%.0f MB/s" : "%.1f MB/s", rate) : "" }
        var icon: String {
            switch channel { case .android: "candybarphone"; case .iphone: "iphone"; case .web: "qrcode" }
        }
    }

    struct Consent: Identifiable {
        let id: UUID
        let peer: String
        let title: String
        let pin: String
    }

    struct AndroidPeer: Identifiable, Hashable { let id: String; let name: String }
    /// A phone running the Rokaconnect app (it checks in every few seconds).
    struct AppPeer: Identifiable, Hashable {
        var id: String { name }; let name: String; let platform: String; var lastSeen: Date
        var battery: Int? = nil; var charging = false          // reported by the phone on each check-in
        var side = "right"                                      // which side of the Mac the phone sits on (edge send)
        /// Checked in within the last 20 s (it checks in every few seconds while awake).
        var online: Bool { Date().timeIntervalSince(lastSeen) < 20 }
    }

    @Published private(set) var transfers: [Transfer] = [] {
        didSet {
            // a transfer just finished → the island shows ✓ Sent / Saved for a moment
            let wasDone = Set(oldValue.filter { $0.state == .done }.map(\.id))
            let oldIDs = Set(oldValue.map(\.id))
            if let t = transfers.first(where: { $0.state == .done && !wasDone.contains($0.id) && oldIDs.contains($0.id) }) {
                justFinished = t
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in if self?.justFinished?.id == t.id { self?.justFinished = nil } }
            }
        }
    }
    @Published var justFinished: Transfer?
    @Published private(set) var consent: Consent?
    @Published var androidPeers: [AndroidPeer] = []
    /// Files this Mac offers to phones (browser page + phone app).
    @Published var outbox: [URL] = []
    /// Stable id per offered file, and which phone it's meant for (nil = any phone).
    private(set) var outboxIDs: [URL: Int] = [:]
    private(set) var outboxTargets: [URL: String] = [:]
    private var nextOutboxID = Int(Date().timeIntervalSince1970) % 1_000_000 * 1000
    @Published var appPeers: [AppPeer] = []
    /// Phones that checked in recently — shown as send targets.
    var onlinePhones: [AppPeer] { appPeers.filter { $0.online } }
    /// Every phone with the app this Mac knows (online ones first) — the island's send targets after a drop.
    /// A phone that is asleep still shows: files sent to it wait and go as soon as it checks in again.
    var sendTargets: [AppPeer] { appPeers.filter(\.online) + appPeers.filter { !$0.online } }

    /// Phones that checked in before are remembered (name + platform only), so they show up even right after
    /// the Mac app starts or while the phone sleeps. Stored locally in this Mac's preferences.
    private static let knownKey = "knownPhones"
    private func rememberPhones() {
        let list = appPeers.prefix(5).map { ["name": $0.name, "platform": $0.platform] }
        UserDefaults.standard.set(Array(list), forKey: Self.knownKey)
    }
    private func loadKnownPhones() {
        let list = UserDefaults.standard.array(forKey: Self.knownKey) as? [[String: String]] ?? []
        appPeers = list.compactMap { d in
            guard let n = d["name"], !n.isEmpty else { return nil }
            return AppPeer(name: n, platform: d["platform"] ?? "android", lastSeen: .distantPast)
        }
    }

    // ── automatic clipboard sync ─────────────────────────────────────────────
    private var clipWatch: Timer?
    private var lastChangeCount = NSPasteboard.general.changeCount
    /// The last text that arrived FROM the phone — never sent back (no ping-pong).
    var lastFromPhone: String?

    /// Checks the Mac clipboard twice a second; new text is queued for the phone (silently).
    func startClipboardWatch() {
        clipWatch?.invalidate()
        clipWatch = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            let pb = NSPasteboard.general
            guard pb.changeCount != self.lastChangeCount else { return }
            self.lastChangeCount = pb.changeCount
            // passwords and one-time codes from password managers are never sent to the phone
            guard Settings.shared.autoClipboard, !Safety.clipboardIsPrivate(pb), let text = pb.string(forType: .string), !text.isEmpty,
                  text != self.lastFromPhone, text.utf8.count <= 1_000_000 else { return }
            self.pendingClip = (text, Date())          // no history entry: automatic copies stay quiet
            EdgeWatch.shared.push(["e": "files"])    // the phone checks in at once (it only checks in slowly by itself now)
        }
    }

    /// Clipboard text waiting to be delivered to the next phone that checks in (Mac → phone).
    private var pendingClip: (text: String, at: Date)?

    private var pendingClipRecord: UUID?

    /// Hands the waiting clipboard to the phone that just checked in (once; expires after 2 minutes).
    func takePendingClip() -> String? {
        guard let p = pendingClip else { return nil }
        pendingClip = nil
        if let id = pendingClipRecord { pendingClipRecord = nil; update(id) { $0.state = Date().timeIntervalSince(p.at) < 120 ? .done : .failed("Phone didn't connect"); $0.progress = 1 } }
        return Date().timeIntervalSince(p.at) < 120 ? p.text : nil
    }

    func phoneCheckedIn(_ name: String, platform: String, battery: Int? = nil, charging: Bool? = nil, side: String? = nil, fx: String? = nil, fxAt: Double? = nil) {
        if let fx, let fxAt { Settings.shared.adoptFx(fx, at: fxAt) }      // the phone's newer effect pick
        // lets the USB accessory mode switch plugged-in Android phones (only once a phone with the app is known)
        if platform == "android", !UserDefaults.standard.bool(forKey: "knowsAndroidPhone") { UserDefaults.standard.set(true, forKey: "knowsAndroidPhone") }
        if let i = appPeers.firstIndex(where: { $0.name == name }) {
            appPeers[i].lastSeen = Date()
            if let battery { appPeers[i].battery = battery; appPeers[i].charging = charging ?? false }
            if let side, appPeers[i].side != side { appPeers[i].side = side; EdgeDrop.shared.phoneSideChanged() }
        } else {
            appPeers.insert(AppPeer(name: name, platform: platform, lastSeen: Date(), battery: battery, charging: charging ?? false, side: side ?? "right"), at: 0)
            EdgeDrop.shared.phoneSideChanged()
            rememberPhones()
        }
    }

    /// The phone's live line is still open: it counts as online (it only checks in every 30 s while the line is up,
    /// to save its battery — without this the island said "Not linked" between check-ins).
    func phoneAlive(_ name: String) {
        if let i = appPeers.firstIndex(where: { $0.name == name }) { appPeers[i].lastSeen = Date() }
    }

    /// Island → Devices → "Ring phone": the phone rings loudly on its next check-in (a few seconds; instantly-ish by cable).
    @Published private(set) var ringRequested: Set<String> = []
    func ring(_ phone: AppPeer) { ringRequested.insert(phone.name); EdgeWatch.shared.push(["e": "files"]) }   // phone checks in now
    /// Called when that phone checks in: true once, then the request is cleared.
    func takeRing(_ phone: String) -> Bool { ringRequested.remove(phone) != nil }

    /// Sends straight to a phone running the app: it picks the files up on its next check-in and saves them automatically.
    func sendToPhone(_ urls: [URL], _ phone: AppPeer, edge: Double? = nil) { addToOutbox(urls, to: phone.name, edge: edge) }
    /// Edge send: the height (0 top … 1 bottom) a file left the Mac's screen edge at, so the phone shows it
    /// coming in at the same height.
    private(set) var outboxEdge: [URL: Double] = [:]

    func removeFromOutbox(_ u: URL) { outbox.removeAll { $0 == u }; outboxIDs[u] = nil; outboxTargets[u] = nil; outboxEdge[u] = nil }

    private var consentWaiters: [UUID: (Bool) -> Void] = [:]
    private var consentQueue: [Consent] = []
    private let landing = PortalLanding()

    private var ticker: Timer?
    init() {
        loadKnownPhones()
        // refresh "online" / "asleep" every few seconds (phones stay in the list; see rememberPhones)
        ticker = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self, !self.appPeers.isEmpty else { return }
            self.objectWillChange.send()
        }
    }

    var active: Transfer? { transfers.first { $0.state == .active || $0.state == .waiting || $0.state == .paused } }
    /// The transfer the open island shows controls for (a file from a phone that can be paused or cancelled).
    var stripTransfer: Transfer? { transfers.first { $0.tid != nil && ($0.state == .active || $0.state == .waiting || $0.state == .paused) } }

    func transfer(_ id: UUID) -> Transfer? { transfers.first { $0.id == id } }
    // Pause / Resume / Cancel from the island or Settings: a file coming in goes to RecvSessions, one going out to the phone below
    func pause(_ id: UUID) { control(id, "pause") }
    func resume(_ id: UUID) { control(id, "resume") }
    func cancel(_ id: UUID) { control(id, "cancel") }
    private func control(_ id: UUID, _ op: String) {
        guard let t = transfer(id), let tid = t.tid else { return }
        if t.direction == .outgoing { outgoingOp(tid, op, byPhone: false); return }
        switch op {
        case "pause": RecvSessions.shared.pause(tid, byPhone: false)
        case "resume": RecvSessions.shared.resume(tid)
        default: RecvSessions.shared.cancel(tid, byPhone: false)
        }
    }

    // MARK: files going to the phone (pause / resume / cancel)
    //
    // The phone downloads a file it was sent ("get"). Each such download has a tid ("o" + its outbox number) that both sides
    // use for Pause / Resume / Cancel. Pausing just closes the connection: the phone keeps what it has, and when it asks again
    // it says how much it already has ("offset"), so only the rest is sent.

    /// The live connection and the file of each download in progress, by tid (main thread only).
    var outConns: [String: NWConnection] = [:]
    var outFiles: [String: URL] = [:]
    static func isOutgoingTid(_ s: String) -> Bool { s.count >= 2 && s.count <= 20 && s.hasPrefix("o") && s.dropFirst().allSatisfy(\.isNumber) }

    /// The latest record of the download with this tid (a resumed download keeps using its first record).
    func outgoing(_ tid: String) -> Transfer? { transfers.first { $0.direction == .outgoing && $0.tid == tid } }

    /// `byPhone`: the phone pressed the button (it already knows), else the Mac did and the phone is told over its live line.
    func outgoingOp(_ tid: String, _ op: String, byPhone: Bool) {
        let t = outgoing(tid)
        switch op {
        case "pause":
            outConns.removeValue(forKey: tid)?.cancel()
            if let t { update(t.id) { $0.state = .paused; $0.note = byPhone ? "Paused on phone" : "Paused" } }
        case "resume":
            if let t, t.state == .paused { update(t.id) { $0.state = .waiting; $0.note = "Waiting for phone…" } }
        case "cancel":
            outConns.removeValue(forKey: tid)?.cancel()
            if let t { finish(t.id, error: byPhone ? "Cancelled on phone" : "Cancelled") }
            // a direct send is not offered again (otherwise the phone would fetch it on its next check-in)
            if let u = outFiles.removeValue(forKey: tid), outboxTargets[u] != nil { removeFromOutbox(u) }
        default: return
        }
        if !byPhone { EdgeWatch.shared.push(["e": "xfer", "op": op, "tid": tid]) }
    }

    // MARK: records (always call on main)

    @discardableResult
    func begin(_ dir: Direction, _ channel: Channel, peer: String, title: String, state: State = .active, file: URL? = nil, size: Int64 = 0, animate: Bool = true, tid: String? = nil) -> UUID {
        var t = Transfer(direction: dir, channel: channel, peer: peer, title: title, state: state)
        t.total = size; t.tid = tid
        if dir == .outgoing && animate { landing.launch(file: file, label: title) }     // edge sends have their own portal
        transfers.insert(t, at: 0)
        if transfers.count > 50 { transfers.removeLast(transfers.count - 50) }
        return t.id
    }

    func update(_ id: UUID, _ change: (inout Transfer) -> Void) {
        guard let i = transfers.firstIndex(where: { $0.id == id }) else { return }
        change(&transfers[i])
    }

    /// Progress 0…1; also works out the live speed (bytes moved since the first progress ÷ seconds).
    /// `rate` (MB/s), when the sender measured it (a resumed transfer starts above 0 %, so it can't be worked out from the percentage).
    func progress(_ id: UUID, _ p: Double, rate: Double? = nil) {
        update(id) {
            $0.progress = p
            if $0.state == .waiting || $0.state == .paused { $0.state = .active; $0.note = "" }
            if let rate { $0.rate = rate; return }
            guard $0.total > 0, p > 0 else { return }
            if $0.movingSince == nil { $0.movingSince = Date(); return }
            let secs = Date().timeIntervalSince($0.movingSince!)
            if secs > 0.4 { $0.rate = p * Double($0.total) / 1_048_576 / secs }
        }
    }
    /// Sets the size once it's known (Quick Share learns it after the offer).
    func setTotal(_ id: UUID, _ bytes: Int64) { update(id) { $0.total = bytes } }

    func finish(_ id: UUID, files: [URL] = [], error: String? = nil, land: Bool = true) {
        update(id) {
            $0.files += files
            if case .declined = $0.state { return }
            $0.state = error.map { .failed($0) } ?? .done
            if error == nil { $0.progress = 1 }
        }
        guard land, error == nil, let t = transfers.first(where: { $0.id == id }), t.direction == .incoming else { return }
        let first = files.first ?? t.files.first
        landing.land(file: first, style: PortalReceiver.landingStyle(""), label: first?.lastPathComponent ?? t.title, from: t.peer)
    }

    /// Records a transfer that already completed.
    func recordReceived(_ channel: Channel, peer: String, title: String, file: URL?) {
        let id = begin(.incoming, channel, peer: peer, title: title)
        update(id) { $0.state = .done; $0.progress = 1; if let file { $0.files = [file] } }
    }

    // MARK: consent

    /// Asks the user (in the island) whether to accept an incoming transfer. Times out as "decline" after 60 s.
    func askConsent(peer: String, title: String, pin: String, _ reply: @escaping (Bool) -> Void) {
        let c = Consent(id: UUID(), peer: peer, title: title, pin: pin)
        consentWaiters[c.id] = reply
        if consent == nil { consent = c } else { consentQueue.append(c) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in self?.answer(c.id, false) }
    }

    func answer(_ id: UUID, _ accept: Bool) {
        guard let reply = consentWaiters.removeValue(forKey: id) else { return }
        consentQueue.removeAll { $0.id == id }
        if consent?.id == id { consent = consentQueue.isEmpty ? nil : consentQueue.removeFirst() }
        reply(accept)
    }

    // MARK: outbox / staging

    func addToOutbox(_ urls: [URL], to phone: String? = nil, edge: Double? = nil) {
        for u in urls {
            if !outbox.contains(u) { outbox.append(u) }
            nextOutboxID += 1; outboxIDs[u] = nextOutboxID     // a fresh id makes phones fetch it again
            outboxTargets[u] = phone
            outboxEdge[u] = edge
        }
        if phone != nil { EdgeWatch.shared.push(["e": "files"]) }   // the phone fetches at once (if its live line is open)
    }

    func pickFiles(_ done: @escaping ([URL]) -> Void) {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true; p.canChooseDirectories = false; p.canChooseFiles = true
        NSApp.activate(ignoringOtherApps: true)
        p.begin { r in if r == .OK { done(p.urls) } }
    }

    static func size(_ url: URL) -> Int64 {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
    }

    static func uniqueDestination(_ name: String) -> URL {
        let folder = PortalReceiver.folder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let safe = (name as NSString).lastPathComponent.replacingOccurrences(of: ":", with: "-")
        let clean = safe.isEmpty || safe.hasPrefix(".") ? "file" + safe : safe
        var url = folder.appendingPathComponent(clean); var i = 1
        let base = (clean as NSString).deletingPathExtension, ext = (clean as NSString).pathExtension
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent(ext.isEmpty ? "\(base) \(i)" : "\(base) \(i).\(ext)"); i += 1
        }
        return url
    }
}
