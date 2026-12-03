import AppKit
import Network
import CryptoKit

import os
/// Step log (Console.app → Rokaconnect → EdgeDrop): when a drag starts and ends, and when files reach the edge.
private let edgeLog = Logger(subsystem: "com.rokaconnect.app", category: "EdgeDrop")

// ─────────────────────────────────────────────────────────────────────────────
// Edge send, Mac → phone: drag files to the screen edge on the side where the phone sits (it tells the Mac which
// side) and they go straight to the phone — no device to pick. The picture leaves through the edge portal, and the
// phone shows it coming in through its own facing edge at the same height.
//
// A thin strip along that edge catches the drop. It lets every click through, and only catches while files are
// being dragged (the app already watches drags for that), so it never gets in the way.
// ─────────────────────────────────────────────────────────────────────────────

final class EdgeDrop {
    static let shared = EdgeDrop()
    private(set) var dragging = false
    private var panel: NSPanel?
    private var side = "right"

    /// The phone edge sends go to: the one online right now, else the one seen last (files wait until it checks in).
    var phone: TransferHub.AppPeer? { TransferHub.shared.sendTargets.first }

    /// Called as the mouse moves: true while files are being dragged anywhere on screen.
    func setDragging(_ on: Bool) {
        guard on != dragging else { return }
        dragging = on
        edgeLog.notice("file drag \(on ? "started" : "ended") · phone \(self.phone == nil ? "none" : "known") on the Mac's \(self.phone?.side ?? "-")")
        DispatchQueue.main.async {
            if on, let phone = self.phone { self.show(side: phone.side) }
            else { self.panel?.ignoresMouseEvents = true; self.panel?.orderOut(nil) }     // gone when nothing is dragged
        }
    }

    /// The phone moved to the other side (its setting changed): put the strip on the new side next time.
    func phoneSideChanged() { DispatchQueue.main.async { self.panel?.orderOut(nil); self.panel = nil } }

    private func show(side: String) {
        guard let sc = NSScreen.main ?? NSScreen.screens.first else { return }
        let f = sc.visibleFrame, w: CGFloat = 24        // wide enough that the drop needn't be right at the edge
        let frame = NSRect(x: side == "left" ? f.minX : f.maxX - w, y: f.minY, width: w, height: f.height)
        if panel == nil || self.side != side {
            panel?.orderOut(nil)
            let p = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = false
            // the island's level: drops are offered to it (a screen-saver-level window was skipped by drag and drop)
            p.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
            p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            p.contentView = EdgeDropView(frame: NSRect(origin: .zero, size: frame.size))
            panel = p; self.side = side
        }
        panel?.setFrame(frame, display: true)
        panel?.ignoresMouseEvents = false
        panel?.orderFrontRegardless()
        edgeLog.notice("edge strip open on the \(side) (x \(Int(frame.minX)), \(Int(frame.width)) wide)")
    }

    /// The Mac height of a drop (0 top … 1 bottom of the screen) → the phone's height. The inverse of the mapping
    /// EdgeLanding uses for the other direction, so a file keeps its height across both screens.
    static func phoneY(fromMac frac: Double) -> Double { min(max((frac - 0.12) / 0.76, 0), 1) }

    /// A small JPEG of the file being dragged (base64), made once per drag and sent with the hovers.
    private var peek: String?
    private var peekSent = false
    fileprivate func dragBegan(_ urls: [URL]) {
        peek = nil; peekSent = false
        guard let u = urls.first else { return }
        PortalLanding.thumbnail(u) { img in
            // 200 px, JPEG — about 10–20 KB, quick over the live line
            let target = NSSize(width: 200, height: 200)
            let small = NSImage(size: target); small.lockFocus()
            img.draw(in: NSRect(origin: .zero, size: target), from: .zero, operation: .copy, fraction: 1); small.unlockFocus()
            if let tiff = small.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
               let jpg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.7]) {
                DispatchQueue.main.async { self.peek = jpg.base64EncodedString() }
            }
        }
    }
    fileprivate func hover(_ frac: Double) {
        let y = Self.phoneY(fromMac: frac)
        EdgeLanding.shared.hover(y: y, side: side)
        // the phone opens its portal at the same height, with the item peeking through its edge
        var m: [String: Any] = ["e": "hover", "y": y]
        if let p = peek, !peekSent { m["thumb"] = p; peekSent = true }
        EdgeWatch.shared.push(m)
    }
    fileprivate func leave() { EdgeLanding.shared.leave(); EdgeWatch.shared.push(["e": "leave"]) }

    #if DEBUG   // test aid: the same as dropping `urls` on the edge at mid-height
    func testDrop(_ urls: [URL]) {      // hold at the edge for 3 s (the phone's portal opens live), then drop
        if let p = phone { side = p.side }
        dragBegan(urls)                    // like a real drag entering the edge: makes the peek picture
        for i in 0..<10 { DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.3) { self.hover(0.5) } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.2) { self.drop(urls, frac: 0.5) }
    }
    #endif

    /// Files dropped on the edge: straight to the phone, and out through the portal.
    fileprivate func drop(_ urls: [URL], frac: Double) {
        guard let phone, !urls.isEmpty else { return }
        let y = Self.phoneY(fromMac: frac)
        TransferHub.shared.sendToPhone(urls, phone, edge: y)
        EdgeLanding.shared.depart(urls[0], count: urls.count, to: phone.name, y: y, side: side)
        if Settings.shared.haptics { NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now) }
    }
}

/// The strip's drop target.
private final class EdgeDropView: NSView {
    private var lastHover = Date.distantPast
    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
        // macOS sends mouse and drag events straight THROUGH a window that draws nothing at all, so a fully
        // see-through strip never got the file. A 2 % fill can't be seen but makes the strip count as "there".
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.02).cgColor
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Where the drag is, as 0 (top) … 1 (bottom) of the strip.
    private func frac(_ s: NSDraggingInfo) -> Double {
        let p = convert(s.draggingLocation, from: nil)
        return 1 - Double(p.y / max(bounds.height, 1))
    }
    override func draggingEntered(_ s: NSDraggingInfo) -> NSDragOperation {
        EdgeDrop.shared.dragBegan((s.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? [])
        edgeLog.notice("file over the edge")
        lastHover = Date(); EdgeDrop.shared.hover(frac(s)); return .copy
    }
    override func draggingUpdated(_ s: NSDraggingInfo) -> NSDragOperation {
        if Date().timeIntervalSince(lastHover) > 0.04 { lastHover = Date(); EdgeDrop.shared.hover(frac(s)) }
        return .copy
    }
    override func draggingExited(_ s: NSDraggingInfo?) { EdgeDrop.shared.leave() }
    override func performDragOperation(_ s: NSDraggingInfo) -> Bool {
        edgeLog.notice("dropped on the edge")
        let urls = (s.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        // folders can't be sent; files only
        let files = urls.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true }
        EdgeDrop.shared.drop(files, frac: frac(s))
        return !files.isEmpty
    }
}

/// The phones' live lines (the phone keeps one open while its screen is on). The Mac pushes small messages through
/// them: a file held at the Mac's edge ("hover" + height — the phone opens its portal at the same height), "leave",
/// and "files" (something new for the phone — it fetches at once instead of at its next check-in).
final class EdgeWatch {
    static let shared = EdgeWatch()
    private let lock = NSLock()
    private var lines: [UUID: (conn: NWConnection, key: SymmetricKey)] = [:]

    /// The last send on each line: the next one waits for it, so messages arrive in order (separate sends used to
    /// overtake each other, and the phone's glow jumped back and forth).
    private var tails: [UUID: Task<Void, Never>] = [:]

    func add(_ conn: NWConnection, _ key: SymmetricKey) -> UUID { let id = UUID(); lock.withLock { lines[id] = (conn, key) }; return id }
    func remove(_ id: UUID) { lock.withLock { lines[id] = nil; tails[id] = nil } }

    func push(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message) else { return }
        lock.withLock {
            for (id, l) in lines {
                let before = tails[id]
                tails[id] = Task { _ = await before?.value; try? await l.conn.sendFrame(data, l.key) }
            }
        }
    }
}
