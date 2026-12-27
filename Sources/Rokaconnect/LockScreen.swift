import AppKit
import SwiftUI
import AVFoundation
import os

private let lockLog = Logger(subsystem: "com.rokaconnect.app", category: "LockScreen")

// Note: on macOS 27 Apple draws the lock screen above every app window (even with private APIs),
// so Rokaconnect can't show anything ON the lock screen. It plays the unlock animation right after
// you unlock instead, in a normal window — no private API needed.

// MARK: - Unlock animation in the notch

/// Locked → unlocked state of the lock-screen island.
/// The steps of the unlock animation.
final class LockIslandModel: ObservableObject {
    enum Phase { case start, locked, unlocked, end }
    @Published var phase = Phase.start
    /// true = the lock is closing ("Locked"), false = it springs open ("Unlocked").
    var locking = false
    /// Width of the normal island right now, so the animation starts and ends exactly matching it.
    var mainWidth: CGFloat = 200
}

/// Right after you unlock: the island (starting exactly like the normal one) grows to show a lock,
/// the lock springs open (iPhone-style) with "Unlocked", then it shrinks back to the normal island —
/// no fading, so the hand-over back to the normal island is seamless.
struct LockIslandView: View {
    let notchWidth: CGFloat, notchHeight: CGFloat
    @ObservedObject var model: LockIslandModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let e = IslandMetrics.ear
        let width: CGFloat = {
            switch model.phase {
            case .start, .end: return model.mainWidth
            // the end state (open when unlocking, closed when locking) is wide, to fit the word
            case .locked: return notchWidth + 2 * (IslandMetrics.compactSide + (model.locking ? 42 : 0)) + 2 * e
            case .unlocked: return notchWidth + 2 * (IslandMetrics.compactSide + (model.locking ? 0 : 42)) + 2 * e
            }
        }()
        let side = (width - notchWidth - 2 * e) / 2
        let showIcon = model.phase == .locked || model.phase == .unlocked
        let open = model.phase == .unlocked
        let showWord = model.locking ? model.phase == .locked : open
        ZStack(alignment: .top) {
            // the notch stays black; beside it, Control Center-style glass instead of a black bar
            ControlGlass(cornerRadius: 12).padding(.horizontal, e).padding(.top, -14)
                .opacity(showIcon ? 1 : 0)
            IslandShape(bottomRadius: 10, ear: e).fill(.black).frame(width: notchWidth + 2 * e)
            HStack(spacing: 0) {
                Image(systemName: open ? "lock.open.fill" : "lock.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(open ? Color.green : .white)
                    .contentTransition(.symbolEffect(.replace))
                    .symbolEffect(.bounce, value: open)
                    .frame(width: max(0, side))
                    .opacity(showIcon ? 1 : 0)
                Spacer(minLength: notchWidth)
                Text(model.locking ? "Locked" : "Unlocked").font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(model.locking ? Color.white : Color.green)
                    .lineLimit(1).fixedSize()
                    .frame(width: max(0, side))
                    .opacity(showWord ? 1 : 0)
            }
            .padding(.horizontal, e)
            .frame(height: notchHeight)
            .clipped()
        }
        .frame(width: width, height: notchHeight)
        // grows with a gentle bounce, settles back without one
        .animation(DS.motion(model.phase == .end ? .spring(response: 0.4, dampingFraction: 0.85) : .spring(response: 0.42, dampingFraction: 0.62), reduce: reduceMotion), value: model.phase)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

// MARK: - Styles and sounds

/// The three popup styles in Settings → Lock Screen.
enum LockStyle: String, CaseIterable, Identifiable {
    case faceid, bounce, glow
    var id: String { rawValue }
    var title: String { switch self { case .faceid: "Face ID"; case .bounce: "Lock bounce"; case .glow: "Glow ring" } }
    var icon: String { switch self { case .faceid: "faceid"; case .bounce: "lock.open.fill"; case .glow: "circle.dashed" } }
    static var current: LockStyle { LockStyle(rawValue: Settings.shared.lockStyle) ?? .faceid }
}

/// The Mac's built-in sounds (/System/Library/Sounds), ready to play instantly at lock / unlock time.
enum LockSounds {
    static let available: [String] = {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: "/System/Library/Sounds")) ?? []
        let names = files.filter { $0.hasSuffix(".aiff") }.map { String($0.dropLast(5)) }.sorted()
        return names.isEmpty ? ["Pop", "Tink"] : names
    }()
    /// Loaded once and kept, so playing at lock time needs no file loading (that used to land on the lock animation).
    private static var players: [String: AVAudioPlayer] = [:]

    static func prepare(_ name: String) {
        guard players[name] == nil,
              let p = try? AVAudioPlayer(contentsOf: URL(fileURLWithPath: "/System/Library/Sounds/\(name).aiff")) else { return }
        p.prepareToPlay(); players[name] = p
    }
    static func play(_ name: String) {
        prepare(name)
        guard let p = players[name] else { return }
        p.volume = Float(Settings.shared.soundVolume); p.currentTime = 0; p.play()
    }
}

// MARK: - Face ID and Glow ring popup

/// The steps of the bigger popup (Face ID / Glow ring styles).
final class LockHUDModel: ObservableObject {
    enum Phase { case start, open, scan, done, end }
    @Published var phase = Phase.start
    var style = LockStyle.faceid
    var locking = false
    var mainWidth: CGFloat = 200
}

/// The island drops down from the notch into a small card — like iPhone's Face ID — shows the check, then
/// folds back into the normal island. Unlock: face scan → green check "Unlocked". Lock: → lock "Locked".
struct LockHUDView: View {
    let notchWidth: CGFloat, notchHeight: CGFloat
    @ObservedObject var model: LockHUDModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var spin = false

    var open: Bool { model.phase == .open || model.phase == .scan || model.phase == .done }
    var done: Bool { model.phase == .done }

    var body: some View {
        let e = IslandMetrics.ear
        let w: CGFloat = open ? max(notchWidth + 2 * e + 40, 236) : model.mainWidth
        let h: CGFloat = open ? notchHeight + 156 : notchHeight
        ZStack(alignment: .top) {
            // closed: black, one with the real notch. Open: like the open island — an outline joined to the top of
            // the screen (no black bar across the menu bar) around one Control Center-style glass card
            IslandShape(bottomRadius: 10, ear: e).fill(.black)
                .opacity(open ? 0 : 1)
                .animation(open ? .easeOut(duration: 0.05) : .easeIn(duration: 0.1).delay(0.06), value: open)
            if open {
                // the same look as the open island: a soft shade (keeps white text readable on a white screen) and
                // an outline that starts at the top of the screen, so the card looks joined to the top
                IslandShape(bottomRadius: 30, ear: e).fill(Color.black.opacity(0.16)).blur(radius: 12)
                    .transition(.opacity)
                TopOutline(bottomRadius: 30, ear: e)
                    .stroke(Color.white.opacity(0.5), lineWidth: 1)
                    .padding(.horizontal, 0.5).padding(.bottom, 0.5)
                    .transition(.opacity)
                ControlGlass(cornerRadius: 22)
                    .padding(.horizontal, e + 10).padding(.top, notchHeight + 10).padding(.bottom, 10)
                    .transition(.modifier(active: CCAppear(on: false, scale: 0.9), identity: CCAppear(on: true, scale: 0.9)))
            }
            VStack(spacing: 10) {
                ZStack { model.style == .glow ? AnyView(glow) : AnyView(face) }
                    .frame(width: 66, height: 66)
                VStack(spacing: 2) {
                    Text(title).font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(done && !model.locking ? Color.green : .white)
                        .contentTransition(.opacity)
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(.white.opacity(0.7))
                }
                .lineLimit(1)
            }
            .padding(.top, notchHeight + 22)
            .modifier(CCAppear(on: open, scale: 0.9))                     // fade + grow + un-blur, as Control Center
        }
        .frame(width: w, height: h)
        .clipShape(IslandShape(bottomRadius: open ? 30 : 10, ear: e))
        .animation(DS.motion(open ? .spring(response: 0.3, dampingFraction: 0.86) : .easeIn(duration: 0.13), reduce: reduceMotion), value: open)
        .animation(DS.motion(.spring(response: 0.35, dampingFraction: 0.6), reduce: reduceMotion), value: done)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear { spin = true }
    }

    var title: String {
        if done { return model.locking ? "Locked" : "Unlocked" }
        if model.style == .faceid { return model.locking ? "Locking…" : "Face ID" }
        return model.locking ? "Locking…" : "Unlocking…"
    }
    var subtitle: String {
        let first = NSFullUserName().split(separator: " ").first.map(String.init) ?? ""
        if done { return model.locking ? "See you soon\(first.isEmpty ? "" : ", \(first)")" : "Welcome back\(first.isEmpty ? "" : ", \(first)")" }
        return "Rokaconnect"
    }

    /// Face ID: the face glyph with a light sweeping over it (scanning), then a green check / a lock.
    var face: some View {
        ZStack {
            Image(systemName: done ? (model.locking ? "lock.fill" : "checkmark.circle.fill") : "faceid")
                .font(.system(size: 50, weight: .regular))
                .foregroundStyle(done && !model.locking ? Color.green : .white)
                .contentTransition(.symbolEffect(.replace.downUp))
                .symbolEffect(.bounce, value: done)
            if model.phase == .scan && !reduceMotion {
                // a bright bar slides down the face, like the iPhone scan
                TimelineView(.animation) { t in
                    let y = CGFloat((t.date.timeIntervalSinceReferenceDate * 1.6).truncatingRemainder(dividingBy: 1))
                    LinearGradient(colors: [.clear, Brand.orange.opacity(0.9), .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: 16).offset(y: -33 + y * 66)
                }
                .mask(Image(systemName: "faceid").font(.system(size: 50)))
            }
        }
    }

    /// Glow ring: a brand-gradient ring spins, fills up (unlock) or drains (lock), then the lock pops.
    var glow: some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.1), lineWidth: 5)
            Circle()
                .trim(from: 0, to: ringFill)
                .stroke(AngularGradient(colors: [Brand.orange, Brand.coral, Brand.pink, Brand.orange], center: .center),
                        style: StrokeStyle(lineWidth: 5, lineCap: .round))
                .rotationEffect(.degrees(spin && !reduceMotion ? 270 : -90))
                .animation(reduceMotion ? nil : .linear(duration: 1.6).repeatForever(autoreverses: false), value: spin)
                .animation(.easeInOut(duration: 0.6), value: model.phase)
                .shadow(color: Brand.coral.opacity(0.7), radius: done ? 10 : 4)
            Image(systemName: lockIcon)
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(done && !model.locking ? Color.green : .white)
                .contentTransition(.symbolEffect(.replace))
                .symbolEffect(.bounce, value: done)
        }
        .padding(4)
    }
    var ringFill: CGFloat {
        switch model.phase {
        case .start, .open: return model.locking ? 1 : 0.15
        case .scan: return model.locking ? 0.5 : 0.65
        case .done, .end: return model.locking ? 0.02 : 1
        }
    }
    var lockIcon: String { (done ? !model.locking : model.locking) ? "lock.open.fill" : "lock.fill" }
}

// MARK: - Controller

/// Watches unlock and plays the picked popup in the notch; also plays it before Rokaconnect locks the Mac.
final class LockScreenController {
    enum Kind { case lock, unlock }
    /// Notch size, and a way to hide the normal island while the animation plays.
    var notch: () -> (width: CGFloat, height: CGFloat) = { (180, 32) }
    var setMainIslandHidden: (Bool) -> Void = { _ in }
    private var panel: NSPanel?
    private let model = LockIslandModel()
    private let hud = LockHUDModel()

    init() {
        let c = DistributedNotificationCenter.default()
        c.addObserver(self, selector: #selector(unlocked), name: .init("com.apple.screenIsUnlocked"), object: nil)
        LockSounds.prepare(Settings.shared.lockSoundName); LockSounds.prepare(Settings.shared.unlockSoundName)
    }

    /// macOS says the Mac was unlocked (Touch ID, Apple Watch or password) → wait for the lock screen to slide away, then animate.
    @objc func unlocked() {
        lockLog.notice("unlocked — popup \(Settings.shared.lockScreen ? "on" : "off", privacy: .public)")
        guard Settings.shared.lockScreen else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { self.play(.unlock) }
    }

    /// Settings → Lock Screen → a style's Unlock / Lock button: shows it now, with its sound.
    func preview(_ kind: Kind = .unlock) {
        let s = Settings.shared
        play(kind) {
            if kind == .unlock, s.unlockSound { LockSounds.play(s.unlockSoundName) }
            if kind == .lock, s.lockSound { LockSounds.play(s.lockSoundName) }
        }
    }

    /// Locks the Mac from Rokaconnect (island → Lock Mac, or the phone): the lock popup first, then the real lock.
    /// Returns false when this macOS can't lock from an app.
    @discardableResult func lockWithAnimation() -> Bool {
        guard MacActions.canLock else { return false }
        guard Settings.shared.lockScreen else { return MacActions.lock() }
        play(.lock)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.25) { MacActions.lock() }    // the lock sound plays when macOS locks
        return true
    }

    /// Width of the normal island (set by the app) — the animation begins and ends at exactly this size.
    var mainIslandWidth: () -> CGFloat = { 200 }

    private func play(_ kind: Kind, atDone: (() -> Void)? = nil) {
        hide()
        guard let sc = NSScreen.main ?? NSScreen.screens.first else { return }
        let style = LockStyle.current
        let (w, h) = notch()
        let big = style != .bounce
        let size = NSSize(width: 520, height: big ? h + 180 : 80)
        let p = NSPanel(contentRect: NSRect(x: sc.frame.midX - size.width / 2, y: sc.frame.maxY - size.height, width: size.width, height: size.height),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = false; p.ignoresMouseEvents = true
        p.level = .statusBar + 2                                   // just above the normal island
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        var steps: [(Double, () -> Void)] = []
        if big {
            hud.style = style; hud.locking = kind == .lock; hud.mainWidth = mainIslandWidth(); hud.phase = .start
            p.contentView = NSHostingView(rootView: LockHUDView(notchWidth: w, notchHeight: h, model: hud))
            steps = [(0.08, { self.hud.phase = .open }), (0.35, { self.hud.phase = .scan }),
                     (1.05, { self.hud.phase = .done; atDone?() }), (2.2, { self.hud.phase = .end })]
        } else {
            model.mainWidth = mainIslandWidth(); model.locking = kind == .lock; model.phase = .start
            p.contentView = NSHostingView(rootView: LockIslandView(notchWidth: w, notchHeight: h, model: model))
            let first: LockIslandModel.Phase = kind == .lock ? .unlocked : .locked
            let second: LockIslandModel.Phase = kind == .lock ? .locked : .unlocked
            steps = [(0.1, { self.model.phase = first }), (0.55, { self.model.phase = second; atDone?() }), (1.55, { self.model.phase = .end })]
        }
        p.orderFrontRegardless()
        panel = p
        // it looks exactly like the normal island, so hiding the normal one under it can't be seen
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { self.setMainIslandHidden(true) }
        for (t, f) in steps { DispatchQueue.main.asyncAfter(deadline: .now() + t) { if self.panel === p { f() } } }
        DispatchQueue.main.asyncAfter(deadline: .now() + (big ? 2.75 : 2.1)) { if self.panel === p { self.hide() } }
    }

    /// Shows the normal island first, then removes the animation window on top of it (no blink).
    private func hide() {
        guard let p = panel else { return }
        panel = nil
        setMainIslandHidden(false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { p.orderOut(nil) }
    }
}
