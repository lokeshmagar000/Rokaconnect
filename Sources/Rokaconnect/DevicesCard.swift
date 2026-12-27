import SwiftUI
import AppKit


/// The island's "Your devices" widget, laid out like Control Center: two battery tiles (this Mac, the phone) and two
/// pill-shaped quick actions (Send files, Keep awake). Lock Mac and Ring phone are round buttons beside the notch
/// (NotchSideActions). Each piece is its own Control Center-style
/// glass (see ControlGlass); sizes are Control Center's own (62 pt tiles, 34 pt icon circles, 12 pt gaps).
struct DevicesCard: View {
    @ObservedObject var power: Power
    @ObservedObject var hub = TransferHub.shared
    @ObservedObject var awake = KeepAwake.shared
    var collapse: () -> Void = {}
    @Environment(\.colorScheme) private var scheme

    var phone: TransferHub.AppPeer? { hub.onlinePhones.first }

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                BatteryTile(level: power.level, charging: power.charging, icon: "laptopcomputer", name: "MacBook", order: 0)
                BatteryTile(level: phone?.battery, charging: phone?.charging ?? false, icon: "smartphone",
                            name: phone.map { shortName($0.name) } ?? "Phone", order: 1)
            }
            HStack(spacing: 12) {
                // works for a sleeping phone too: the files wait and go when it next checks in
                ActionPill(icon: "arrow.up.doc.fill", title: "Send files", subtitle: "To phone", enabled: hub.sendTargets.first != nil) {
                    guard let target = phone ?? hub.sendTargets.first else { return }
                    collapse(); hub.pickFiles { hub.sendToPhone($0, target) }
                }
                ActionPill(icon: awake.on ? "sun.max.fill" : "moon.fill", title: "Keep awake", subtitle: awake.on ? "On" : "Off",
                           active: awake.on) { awake.toggle() }
            }
        }
    }

    /// "Galaxy S24 Ultra" → "S24 Ultra", "Lok's Galaxy A55" → "Galaxy A55" (fits in the tile).
    func shortName(_ n: String) -> String {
        var s = n.replacingOccurrences(of: "Samsung ", with: "")
        if s.hasPrefix("Galaxy S") || s.hasPrefix("Galaxy Z") { s = String(s.dropFirst(7)) }
        if let r = s.range(of: "’s ") ?? s.range(of: "'s ") { s = String(s[r.upperBound...]) }
        return s
    }
}

/// Lock Mac and Ring phone as round glass buttons on each side of the notch, in the menu bar strip, so the open
/// island reaches up to the top of the screen. Each sits in the middle of the space beside the notch.
struct NotchSideActions: View {
    let notchWidth: CGFloat
    let notchHeight: CGFloat
    var collapse: () -> Void = {}
    @ObservedObject var hub = TransferHub.shared
    @State private var ringing = false

    var body: some View {
        let phone = hub.onlinePhones.first
        let size = min(30, notchHeight - 2)      // fits in the menu bar strip, touching its top
        HStack(spacing: 0) {
            // the icons sit next to the notch, the names on the outside: "Lock Mac 🔒 [notch] 🔔 Ring phone"
            CircleAction(icon: "lock.fill", label: "Lock Mac", size: size, iconFirst: false) {
                collapse(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { (NSApp.delegate as? AppDelegate)?.lockScreen.lockWithAnimation() }
            }
            .frame(maxWidth: .infinity)
            Color.clear.frame(width: notchWidth, height: 1)
            CircleAction(icon: ringing ? "bell.and.waves.left.and.right.fill" : "bell.fill",
                         label: ringing ? "Ringing" : "Ring phone", size: size, active: ringing, enabled: phone != nil) {
                guard let phone else { return }
                hub.ring(phone); ringing = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 8) { ringing = false }
            }
            .frame(maxWidth: .infinity)
        }
        .frame(height: notchHeight)
        .padding(.top, 1)
    }
}

/// A round glass button with its name written beside it.
/// When on it turns white with the icon in the Mac's accent colour, like Control Center's round buttons.
struct CircleAction: View {
    let icon: String
    let label: String
    var size: CGFloat = 30
    var active = false
    var enabled = true
    var iconFirst = true          // false: the name first, then the circle
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                if !iconFirst { name }
                circle
                if iconFirst { name }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScale())
        .help(label)
        .accessibilityLabel(label)
        .opacity(enabled ? 1 : 0.45)
        .disabled(!enabled)
        .animation(.spring(response: 0.35, dampingFraction: 0.7), value: active)
    }

    var circle: some View {
                ZStack {
                    if active { Circle().fill(.white) } else { ControlGlass(cornerRadius: size / 2, light: scheme == .light) }
                    Image(systemName: icon).font(.system(size: size * 0.42, weight: .semibold))
                        .symbolEffect(.bounce, value: active)
                        .foregroundStyle(active ? Color.accentColor : Color.primary)
                }
                .frame(width: size, height: size)
    }

    /// The button's name beside the circle, like Control Center's tile titles.
    var name: some View {
        Text(label).font(.system(size: 12, weight: .semibold)).lineLimit(1)
            .foregroundStyle(active ? Color(red: 0.62, green: 0.8, blue: 1) : Color.primary)
            .fixedSize()
    }
}

/// One battery tile, like Control Center's Display / Sound tiles: name and percentage on top, a thin bar under it
/// that fills when the island opens. The bar is white, red at 20 % or less; a bolt while charging.
struct BatteryTile: View {
    let level: Int?
    var charging = false
    let icon: String
    let name: String
    var order = 0
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    var barColor: Color { (level ?? 100) <= 20 ? Color(red: 1, green: 0.27, blue: 0.23) : .primary }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 4) {
                Text(name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 4)
                if charging { Image(systemName: "bolt.fill").font(.system(size: 11, weight: .semibold)).transition(.scale.combined(with: .opacity)) }
                Text(level.map { "\($0)%" } ?? "—").font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .contentTransition(.numericText())
            }
            HStack(spacing: 8) {
                Image(systemName: icon).font(.system(size: 11, weight: .medium))
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.25))
                        Capsule().fill(barColor).frame(width: g.size.width * (shown ? CGFloat(level ?? 0) / 100 : 0))
                    }
                }
                .frame(height: 4)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 62).frame(maxWidth: .infinity)
        .background(ControlGlass(cornerRadius: 22, light: scheme == .light))
        .onAppear {
            if reduceMotion { shown = true; return }
            withAnimation(.spring(response: 0.9, dampingFraction: 0.8).delay(0.08 + Double(order) * 0.07)) { shown = true }
        }
        .animation(.spring(response: 0.5, dampingFraction: 0.8), value: level)
        .animation(.spring(response: 0.4, dampingFraction: 0.7), value: charging)
    }
}

/// A quick action, like Control Center's Wi-Fi / Bluetooth tiles: an icon circle, a title and a small line under it.
/// When on, the circle turns white with the icon in the Mac's accent colour and the small line turns light blue.
struct ActionPill: View {
    let icon: String
    let title: String
    let subtitle: String
    var active = false
    var enabled = true
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                ZStack {
                    if active { Circle().fill(.white) } else {
                        // Control Center's off icon: a lighter, frosted disc on the tile's glass with a thin soft rim
                        Circle().fill(.white.opacity(0.2))
                            .overlay(Circle().strokeBorder(.white.opacity(0.5), lineWidth: 1))
                    }
                    Image(systemName: icon).font(.system(size: 15, weight: .semibold))
                        .symbolEffect(.bounce, value: active)
                        .foregroundStyle(active ? Color.accentColor : Color.primary)
                }
                .frame(width: 34, height: 34)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Text(subtitle).font(.system(size: 12)).lineLimit(1)
                        .foregroundStyle(active ? Color(red: 0.62, green: 0.8, blue: 1) : Color.primary.opacity(0.85))
                }
                Spacer(minLength: 0)
            }
            .padding(.leading, 14)
            .frame(height: 62).frame(maxWidth: .infinity)
            .background(ControlGlass(cornerRadius: 31, light: scheme == .light))
            .contentShape(Capsule())
        }
        .buttonStyle(PressScale())
        .opacity(enabled ? 1 : 0.45)
        .disabled(!enabled)
        .animation(.spring(response: 0.35, dampingFraction: 0.7), value: active)
    }
}

/// Squeezes a little while pressed and springs back.
struct PressScale: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.6), value: configuration.isPressed)
    }
}

