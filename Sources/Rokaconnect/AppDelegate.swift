import AppKit
import SwiftUI
import Combine
import AVFoundation


final class IslandPanel: NSPanel {
    override var canBecomeKey: Bool { false }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var panel: IslandPanel!
    var statusItem: NSStatusItem!
    var settingsWindow: NSWindow?
    let power = Power()
    let airpods = AirPods()
    lazy var buds = GalaxyBuds(airpods: airpods)
    let corners = Corners()
    let portal = PortalReceiver()
    lazy var lockScreen: LockScreenController = {
        let c = LockScreenController()
        c.notch = { [weak self] in (self?.island.notchWidth ?? 180, self?.island.notchHeight ?? 32) }
        c.setMainIslandHidden = { [weak self] hide in hide ? self?.panel.orderOut(nil) : self?.panel.orderFrontRegardless() }
        // the normal island's current width: just the notch, or wider when a transfer is showing beside it
        c.mainIslandWidth = { [weak self] in
            guard let self else { return 200 }
            let busy = TransferHub.shared.active != nil
            return self.island.notchWidth + 2 * IslandMetrics.ear + (busy ? 2 * IslandMetrics.compactSide : 0)
        }
        return c
    }()
    var cancel: Any?

    func applicationDidFinishLaunching(_ n: Notification) {
        buildPanel()
        _ = lockScreen
        _ = buds
        ScreenState.start()         // background checks pause while the screens sleep
        portal.start()
        USBLink.shared.start()      // USB cable mode: links plugged-in phones through the cable (needs adb)
        AOALink.shared.start()      // USB cable mode without USB debugging (Android Open Accessory)
        TransferHub.shared.startClipboardWatch()   // automatic Mac → phone clipboard
        if Settings.shared.androidShare { NearbyShare.shared.start() }
        #if DEBUG   // test aids that send files or skip Quick Share's consent: never in the build people install
        if UserDefaults.standard.bool(forKey: "debugShareSelfTest") { NearbyShare.shared.selfTest() }
        #endif
        #if DEBUG   // test aids: offer / send a file to the phone at launch
        if let p = UserDefaults.standard.string(forKey: "debugOutbox") { TransferHub.shared.addToOutbox([URL(fileURLWithPath: p)]) }
        if let p = UserDefaults.standard.string(forKey: "debugDirect") {    // test aid: send straight to the first phone that checks in
            Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { t in
                if let phone = TransferHub.shared.onlinePhones.first { t.invalidate(); TransferHub.shared.sendToPhone(p.split(separator: "|").map { URL(fileURLWithPath: String($0)) }, phone) }   // several: "a|b|c"
            }
        }
        if UserDefaults.standard.bool(forKey: "debugOpenSettings") {   // test aid: open Settings for a screenshot
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.showSettings() }
        }
        if UserDefaults.standard.bool(forKey: "debugEdgeHover") {   // test aid: a held item gliding up and down the edge for 4 s
            for i in 0..<80 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2 + Double(i) * 0.05) {
                    EdgeLanding.shared.hover(y: 0.5 + 0.35 * sin(Double(i) / 80 * 2 * .pi), side: "right", peek: true)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { EdgeLanding.shared.debugSnapshot(NSTemporaryDirectory() + "edge.png") }
        }
        if let p = UserDefaults.standard.string(forKey: "debugEdgeSend") {   // test aid: an edge drop once the phone checks in
            Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { t in
                if TransferHub.shared.onlinePhones.first != nil { t.invalidate(); EdgeDrop.shared.testDrop([URL(fileURLWithPath: p)]) }
            }
        }
        #endif
        hubWatch = TransferHub.shared.$consent.receive(on: DispatchQueue.main).sink { [weak self] c in self?.consentChanged(c != nil) }
        applyCorners()
        cancel = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in self?.applyCorners() }
        NotificationCenter.default.addObserver(self, selector: #selector(reposition),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "capsule.fill", accessibilityDescription: "Rokaconnect")
        let m = NSMenu()
        hideItem = m.addItem(withTitle: "Hide", action: #selector(toggleHidden), keyEquivalent: "")
        hideItem.target = self
        m.delegate = self
        m.addItem(.separator())
        m.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",").target = self
        m.addItem(.separator())
        m.addItem(withTitle: "Quit Rokaconnect", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = m
    }

    func buildPanel() {
        let screen = NSScreen.main ?? NSScreen.screens[0]
        let inset = screen.safeAreaInsets.top
        var nw: CGFloat = 0
        if inset > 0, let l = screen.auxiliaryTopLeftArea, let r = screen.auxiliaryTopRightArea {
            nw = screen.frame.width - l.width - r.width
        }
        let state = IslandState(notchWidth: nw > 0 ? nw : 180, notchHeight: inset > 0 ? inset : 32)
        island = state
        panel = IslandPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false
        panel.level = .statusBar + 1
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.ignoresMouseEvents = true          // let clicks reach the menu bar until the island is open
        panel.appearance = NSAppearance(named: .darkAqua)   // keep the glass dark so white text stays readable
        let host = NSHostingView(rootView: IslandView(state: state, power: power, airpods: airpods, buds: buds))
        panel.contentView = host
        reposition()
        panel.orderFrontRegardless()
        startTracking()
        if UserDefaults.standard.bool(forKey: "debugExpanded") { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { state.expanded = true } }   // screenshot aid (after launch settles)
        if UserDefaults.standard.string(forKey: "debugSettings") != nil { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.showSettings() } }
        if UserDefaults.standard.bool(forKey: "debugSetup") { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.startSetup() } }
        if !UserDefaults.standard.bool(forKey: "onboarded") { DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self.showWelcome() } }
        if UserDefaults.standard.bool(forKey: "debugLock") {     // test aid: show the lock popup at launch ("debugLockKind lock" for the lock one)
            let kind: LockScreenController.Kind = UserDefaults.standard.string(forKey: "debugLockKind") == "lock" ? .lock : .unlock
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.lockScreen.preview(kind) }
        }
    }

    // MARK: hover tracking (global mouse monitor, so the panel never blocks the menu bar)

    var island: IslandState!
    private var monitors: [Any] = []
    private var collapseWork: DispatchWorkItem?

    private func startTracking() {
        if let g = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved], handler: { [weak self] _ in self?.mouseMoved() }) { monitors.append(g) }
        // while something is being dragged: is it a file? then the island opens to catch it
        if let d = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged], handler: { [weak self] _ in
            guard let self else { return }
            self.mouseMoved(fileDrag: self.isFileDrag())
        }) { monitors.append(d) }
        if let c = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown], handler: { [weak self] _ in
            self?.dragBaseline = NSPasteboard(name: .drag).changeCount      // a new drag will change this
            self?.mouseMoved(click: true)
        }) { monitors.append(c) }
        // lock / unlock sounds
        let dn = DistributedNotificationCenter.default()
        dn.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in self?.didLock() }
        dn.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in self?.didUnlock() }
        if let l = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved], handler: { [weak self] e in self?.mouseMoved(); return e }) { monitors.append(l) }
    }

    static func play(_ name: String) {
        guard let snd = NSSound(named: NSSound.Name(name))?.copy() as? NSSound else { return }
        snd.volume = Float(Settings.shared.soundVolume); snd.play()
    }

    // MARK: lock / unlock — keep Rokaconnect quiet while macOS draws the lock screen

    /// True while the Mac is locked: the island and corners are hidden and skip all work.
    private(set) var screenLocked = false
    /// Was the island showing before the lock (the menu's "Hide" stays respected)?
    private var shownBeforeLock = true
    /// Locked: the lock screen already covers everything, so hiding our windows now can't be seen —
    /// and it leaves macOS nothing of ours to redraw while it animates the lock screen.
    private func didLock() {
        screenLocked = true
        if Settings.shared.lockSound { LockSounds.play(Settings.shared.lockSoundName) }     // picked in Settings → Lock Screen
        shownBeforeLock = panel.isVisible
        var t = Transaction(); t.disablesAnimations = true
        withTransaction(t) { island.expanded = false }
        panel.ignoresMouseEvents = true               // closed: clicks go through again after the unlock
        collapseWork?.cancel(); collapseWork = nil
        EdgeDrop.shared.setDragging(false)
        panel.orderOut(nil)
        corners.hide()
    }

    /// Unlocked: put everything back once, then the unlock animation (if on) plays over it.
    private func didUnlock() {
        screenLocked = false
        if Settings.shared.unlockSound { LockSounds.play(Settings.shared.unlockSoundName) }
        reposition()                                  // also brings the corners back
        if shownBeforeLock { panel.orderFrontRegardless() }
    }

    /// Drag pasteboard count at the last mouse-down; it changes when a new drag starts.
    private var dragBaseline = NSPasteboard(name: .drag).changeCount

    /// True while files (from Finder, Desktop or any app) are being dragged.
    private func isFileDrag() -> Bool {
        let pb = NSPasteboard(name: .drag)
        return pb.changeCount != dragBaseline && (pb.types?.contains(.fileURL) ?? false)
    }

    /// Checks the pointer twice a second, but only while the island is open or the edge strip is up. The app only
    /// hears about mouse moves from the system, and some moves never reach it (tools that move the pointer for you,
    /// or using just the keyboard) — without this check the open island, or the strip on the right edge, could stay
    /// and catch clicks that were meant for the app underneath.
    private var watchdog: Timer?
    private func updateWatchdog() {
        let needed = island?.expanded == true || EdgeDrop.shared.dragging
        if needed, watchdog == nil {
            watchdog = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.mouseMoved() }
        } else if !needed, let w = watchdog { w.invalidate(); watchdog = nil }
    }

    private func mouseMoved(click: Bool = false, fileDrag: Bool = false) {
        defer { updateWatchdog() }
        guard !screenLocked, !UserDefaults.standard.bool(forKey: "debugExpanded"), island?.welcome != true,
              let screen = panel.screen ?? NSScreen.main, let s = island else { return }
        let p = NSEvent.mouseLocation, top = screen.frame.maxY, mid = screen.frame.midX
        // Inclusive hit test, extended above the screen edge: NSRect.contains() excludes maxY, which is exactly
        // where the pointer sits when it is pushed against the top of the screen (that made the island flicker).
        func hit(width w: CGFloat, height h: CGFloat) -> Bool {
            p.x >= mid - w / 2 && p.x <= mid + w / 2 && p.y >= top - h && p.y <= top + 40
        }
        // files being dragged: the screen edge on the phone's side catches them (edge send); otherwise back to normal
        EdgeDrop.shared.setDragging(fileDrag || (EdgeDrop.shared.dragging && NSEvent.pressedMouseButtons != 0))
        if s.expanded && islandPinned { collapseWork?.cancel(); collapseWork = nil; return }
        if s.expanded {
            let w = IslandMetrics.expandedWidth(notch: s.notchWidth) + 2 * IslandMetrics.ear + 40
            let h = IslandMetrics.expandedHeight(notch: s.notchHeight, buds: buds.name != nil, strip: TransferHub.shared.stripTransfer != nil) + 24
            if hit(width: w, height: h) { collapseWork?.cancel(); collapseWork = nil }
            else if collapseWork == nil {
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.island.expanded = false; self.panel.ignoresMouseEvents = true; self.collapseWork = nil
                    self.lastToggle = Date(); self.updateWatchdog()
                }
                collapseWork = work
                // never collapse while the open animation is still running
                let wait = max(0.3, 0.55 - Date().timeIntervalSince(lastToggle))
                DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
            }
        } else if click || Date().timeIntervalSince(lastToggle) > 0.35 {
            let over = hit(width: s.notchWidth + 40, height: s.notchHeight + 4)
            // nothing to show (no transfer)? hovering only bounces the island — it doesn't open (click still does)
            let hasContent = TransferHub.shared.active != nil || TransferHub.shared.justFinished != nil
            if over && !click && !hasContent {
                if !hoverBounced { hoverBounced = true; s.bump += 1
                    if Settings.shared.haptics { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default) } }
                return
            }
            if !over { hoverBounced = false }
            if over, Settings.shared.expandOnHover || click {
                s.expanded = true; panel.ignoresMouseEvents = false; lastToggle = Date()
                if Settings.shared.haptics { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default) }
            }
        }
    }

    private var lastToggle = Date.distantPast
    private var hoverBounced = false     // bounce once per hover, not on every mouse move

    var hideItem: NSMenuItem!
    var hubWatch: AnyCancellable?

    /// The island stays open while it is asking for consent.
    var islandPinned: Bool { TransferHub.shared.consent != nil }

    /// Closes the open island right away (used by the Devices widget before locking or picking files).
    func collapseIsland() {
        collapseWork?.cancel(); collapseWork = nil
        island.expanded = false; panel.ignoresMouseEvents = true; lastToggle = Date()
    }

    func forceOpen() {
        collapseWork?.cancel(); collapseWork = nil
        island.expanded = true; panel.ignoresMouseEvents = false; lastToggle = Date()
        if !panel.isVisible { panel.orderFrontRegardless() }
        updateWatchdog()
    }

    private func consentChanged(_ asking: Bool) {
        if asking {
            forceOpen()
            NSSound(named: "Glass")?.play()
        } else {
            island.expanded = false; panel.ignoresMouseEvents = true; lastToggle = Date()
        }
    }

    @objc func toggleHidden() {
        if panel.isVisible { panel.orderOut(nil) } else { panel.orderFrontRegardless() }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        hideItem.title = panel.isVisible ? "Hide" : "Show"
    }

    /// Rounded screen corners on/off. Rebuilt only when the setting or the screen really changes.
    private var cornersApplied: (on: Bool, frame: NSRect)?
    func applyCorners() {
        guard !screenLocked else { return }
        let on = Settings.shared.corners, frame = NSScreen.main?.frame ?? .zero
        if let a = cornersApplied, a.on == on, a.frame == frame, !on || !corners.panels.isEmpty { return }
        cornersApplied = (on, frame)
        on ? corners.show() : corners.hide()
    }

    @objc func reposition() {
        guard !screenLocked else { return }               // screen changes during lock are redone at unlock
        defer { applyCorners() }
        guard let screen = NSScreen.main else { return }
        let w: CGFloat = 520, h: CGFloat = 340       // room for the tallest open island (Devices with earbuds + a transfer)
        panel.setFrame(NSRect(x: screen.frame.midX - w/2, y: screen.frame.maxY - h, width: w, height: h), display: true)
    }


    @objc func openSettings() {
        if TouchAuth.shared.locked && Settings.shared.faceID {      // "faceID" key now means "lock with Touch ID"
            TouchAuth.shared.authenticate { [weak self] ok in if ok { self?.showSettings() } }
        } else { showSettings() }
    }

    // MARK: welcome & setup

    var setupWindow: NSWindow?

    func showWelcome() {
        island.welcome = true
        panel.ignoresMouseEvents = false
    }

    func startSetup() {
        island.welcome = false
        panel.ignoresMouseEvents = true
        let w = makeGlassWindow(SetupView(close: { [weak self] in
            self?.setupWindow?.close(); self?.setupWindow = nil
        }), title: "Welcome")
        setupWindow = w
        NSApp.activate(ignoringOtherApps: true)
        w.center(); w.makeKeyAndOrderFront(nil)
    }

    func showSettings() {
        if settingsWindow == nil {
            let w = makeGlassWindow(SettingsView(), title: "Rokaconnect")
            settingsWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.center(); settingsWindow?.makeKeyAndOrderFront(nil)
    }
}
