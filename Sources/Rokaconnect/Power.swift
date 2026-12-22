import Foundation
import AppKit
import IOKit.ps

final class Power: ObservableObject {
    @Published var level = 100
    @Published var charging = false
    @Published var justPlugged = false
    private var source: CFRunLoopSource?
    init() {
        update(initial: true)
        // battery: macOS tells us when the charger or the level changes (before, we asked every 2 s)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        source = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            let me = Unmanaged<Power>.fromOpaque(ctx).takeUnretainedValue()
            DispatchQueue.main.async { me.update(initial: false) }
        }, ctx)?.takeRetainedValue()
        if let source { CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode) }
    }
    private func update(initial: Bool) {
        let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let list = IOPSCopyPowerSourcesList(info).takeRetainedValue() as Array
        for ps in list {
            guard let d = IOPSGetPowerSourceDescription(info, ps).takeUnretainedValue() as? [String: Any] else { continue }
            let cur = d[kIOPSCurrentCapacityKey] as? Int ?? 100
            let ch = (d[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
            if ch && !charging && !initial {
                justPlugged = true
                DispatchQueue.main.asyncAfter(deadline: .now() + Settings.shared.overlayDuration) { self.justPlugged = false }
            }
            level = cur; charging = ch
        }
    }
}

/// Whether the Mac's screens are asleep (lid closed, display off, screen saver locked). The background checks
/// (earbuds battery, USB phones) pause while nobody can see the island — battery.
enum ScreenState {
    private(set) static var asleep = false
    static func start() {
        let c = NSWorkspace.shared.notificationCenter
        c.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { _ in asleep = true }
        c.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { _ in asleep = false }
    }
}
