import SwiftUI
import AppKit

// MARK: - State & metrics

final class IslandState: ObservableObject {
    @Published var expanded = false
    @Published var welcome = false
    /// Bumped to make the island give a little bounce (hover with nothing to show, transfer start/finish).
    @Published var bump = 0
    let notchWidth: CGFloat
    let notchHeight: CGFloat
    init(notchWidth: CGFloat, notchHeight: CGFloat) { self.notchWidth = notchWidth; self.notchHeight = notchHeight }
}

enum IslandMetrics {
    static let ear: CGFloat = 6
    static let compactSide: CGFloat = 27
    /// The open island is drawn at 90 % — everything in it (text, rings, buttons) shrinks together.
    static let openScale: CGFloat = 0.9
    static func expandedWidth(notch: CGFloat) -> CGFloat { max(333, notch + 180) }
    /// Open island height: the Devices widget, just below the notch.
    static func expandedHeight(notch: CGFloat, buds: Bool = false, strip: Bool = false) -> CGFloat {
        notch + 236 + (buds ? 50 : 0) + (strip ? IslandTransferStrip.height : 0)      // + the earbuds noise-control row, + a file arriving (Pause / Cancel)
    }
}

// MARK: - Shape

struct IslandShape: Shape {
    var bottomRadius: CGFloat
    var ear: CGFloat
    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { .init(bottomRadius, ear) }
        set { bottomRadius = newValue.first; ear = newValue.second }
    }
    func path(in r: CGRect) -> Path {
        let e = ear, br = min(bottomRadius, (r.height - e) / 2, (r.width - 2 * e) / 2)
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addQuadCurve(to: CGPoint(x: r.minX + e, y: r.minY + e), control: CGPoint(x: r.minX + e, y: r.minY))
        p.addLine(to: CGPoint(x: r.minX + e, y: r.maxY - br))
        p.addQuadCurve(to: CGPoint(x: r.minX + e + br, y: r.maxY), control: CGPoint(x: r.minX + e, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX - e - br, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.maxX - e, y: r.maxY - br), control: CGPoint(x: r.maxX - e, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX - e, y: r.minY + e))
        p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.minY), control: CGPoint(x: r.maxX - e, y: r.minY))
        p.closeSubpath()
        return p
    }
}

/// Behind-window blur, used for the Liquid Glass look.
struct GlassBlur: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    var alpha: CGFloat = 1
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.blendingMode = .behindWindow; v.material = material; v.state = .active
        v.appearance = NSAppearance(named: .darkAqua)
        v.alphaValue = alpha
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

/// Liquid Glass surface: blur + faint tint + bright rim light.
struct LiquidGlass<S: Shape>: View {
    var shape: S
    var body: some View {
        ZStack {
            GlassBlur(material: .popover, alpha: 0.5).clipShape(shape)
            shape.fill(Color.black.opacity(0.12))
            shape.fill(LinearGradient(colors: [.white.opacity(0.14), .clear, .white.opacity(0.04)], startPoint: .top, endPoint: .bottom))
            shape.stroke(LinearGradient(colors: [.white.opacity(0.55), .white.opacity(0.08), .white.opacity(0.25)],
                                        startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1)
        }
    }
}

// MARK: - Island

struct IslandView: View {
    @ObservedObject var state: IslandState
    @ObservedObject var power: Power
    @ObservedObject var airpods: AirPods
    @ObservedObject var buds: GalaxyBuds
    @ObservedObject var settings = Settings.shared
    @ObservedObject var hub = TransferHub.shared
    @State private var pressed = false     // finger/mouse down on the island
    @State private var pop = false         // little bounce when the island opens
    @State private var hop = false         // stretchy bounce: hover with nothing to show, transfers
    @Environment(\.accessibilityReduceMotion) private var reduceMotion   // System Settings → Accessibility → Reduce motion

    enum Live { case none, charging, pods, share, done }

    var live: Live {
        if power.justPlugged && settings.showCharging { return .charging }
        if hub.active != nil { return .share }
        if hub.justFinished != nil { return .done }
        if settings.podsAlerts, airpods.justConnected, airpods.device != nil { return .pods }
        return .none
    }

    var size: CGSize {
        let e = IslandMetrics.ear
        if state.welcome {
            return CGSize(width: IslandMetrics.expandedWidth(notch: state.notchWidth) + 2 * e, height: state.notchHeight + 100)
        }
        if state.expanded { return openSize }
        let extra: CGFloat = live == .none ? 0 : IslandMetrics.compactSide * 2 + 60
        return CGSize(width: state.notchWidth + extra + 2 * e, height: state.notchHeight)
    }

    /// The open island's size on screen: the full layout at `openScale` (the notch part stays the notch's size).
    var openSize: CGSize {
        let f = fullOpenSize, s = IslandMetrics.openScale
        return CGSize(width: f.width * s, height: state.notchHeight + (f.height - state.notchHeight) * s)
    }

    /// The open island's layout size before scaling (also keeps its content at full size while it closes).
    var fullOpenSize: CGSize {
        let w = IslandMetrics.expandedWidth(notch: state.notchWidth) + 2 * IslandMetrics.ear
        if hub.consent != nil { return CGSize(width: w, height: state.notchHeight + 104) }
        return CGSize(width: w, height: IslandMetrics.expandedHeight(notch: state.notchHeight, buds: buds.name != nil, strip: hub.stripTransfer != nil))
    }


    var light: Bool { settings.theme == .light && state.expanded && !state.welcome }
    var glassTint: Color {
        if state.welcome { return .black.opacity(0.15) }
        switch settings.theme {
        case .glass: return .black.opacity(0.1)
        case .dark: return .black.opacity(0.5)
        case .light: return .white.opacity(0.45)
        }
    }
    /// How dark the bottom of the open island is (the top always fades from notch-black).
    var topFadeEnd: Double {
        if settings.theme == .light && !state.welcome { return 0 }
        return settings.backgroundBlur ? 0 : 0.35
    }
    var fg: Color { light ? .black : .white }

    var body: some View {
        let shape = IslandShape(bottomRadius: state.expanded || state.welcome ? 24 : 10, ear: IslandMetrics.ear)
        let open = state.expanded || state.welcome
        ZStack(alignment: .top) {
            // Always real Liquid Glass. The collapsed pill is solid black so it melts into the physical notch;
            // when open, the black fades out downward and the glass shows through.
            GlassBackground(shape: shape, tint: glassTint, clear: settings.theme == .glass)
            shape.fill(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black.opacity(0.85), location: 0.2),
                                              .init(color: .black.opacity(topFadeEnd), location: 1)],
                                      startPoint: .top, endPoint: .bottom))
                .opacity(open ? 1 : 0)
            shape.fill(.black).opacity(open ? 0 : 1)
            Group {
                if state.welcome { WelcomeCard(notch: state.notchHeight).transition(.opacity) }
                else if state.expanded {
                    // keep the open layout at its full size while the shape morphs, so nothing squashes;
                    // it fades in after the island has grown, and out at once when it starts to close
                    // laid out at full size, then shown at 90 % from the notch down (the notch row stays in place)
                    expanded
                        .frame(width: fullOpenSize.width - 2 * IslandMetrics.ear, height: fullOpenSize.height, alignment: .top)
                        .scaleEffect(IslandMetrics.openScale, anchor: .top)
                        .offset(y: state.notchHeight * (1 - IslandMetrics.openScale))
                        .frame(width: openSize.width - 2 * IslandMetrics.ear, height: openSize.height, alignment: .top)
                        .transition(.asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.22).delay(0.1)),
                                                removal: .opacity.animation(.easeIn(duration: 0.08))))
                }
                else {
                    compact.transition(.asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.18).delay(0.14)),
                                                   removal: .opacity.animation(.easeIn(duration: 0.06))))
                }
            }
            .padding(.horizontal, IslandMetrics.ear)
        }
        .frame(width: size.width, height: size.height, alignment: .top)
        .clipShape(shape)                // nothing is ever drawn outside the island, even mid-animation
        // reaction: squeeze while pressed, spring back on release; bounce when it opens
        .scaleEffect(x: pressed ? 0.95 : (pop ? 1.035 : (hop ? 1.07 : 1)),
                     y: pressed ? 0.95 : (pop ? 1.035 : (hop ? 1.16 : 1)), anchor: .top)
        .animation(DS.motion(.spring(response: 0.28, dampingFraction: 0.42), reduce: reduceMotion), value: hop)
        // hover with nothing to show, a transfer starting or finishing → a quick stretchy bounce
        .onChange(of: state.bump) { _, _ in
            guard !reduceMotion else { return }
            hop = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.13) { hop = false }
        }
        .onChange(of: hub.active?.id) { _, id in if id != nil { state.bump += 1 } }
        .onChange(of: hub.justFinished?.id) { _, id in if id != nil { state.bump += 1 } }
        .animation(DS.motion(.spring(response: 0.22, dampingFraction: 0.5), reduce: reduceMotion), value: pressed)
        .animation(DS.motion(.spring(response: 0.3, dampingFraction: 0.45), reduce: reduceMotion), value: pop)
        .simultaneousGesture(DragGesture(minimumDistance: 0)
            .onChanged { _ in if !pressed { pressed = true; NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now) } }
            .onEnded { _ in pressed = false })
        .onChange(of: state.expanded) { _, open in
            guard open, !reduceMotion else { return }   // no bounce when Reduce motion is on
            pop = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { pop = false }
        }
        .foregroundStyle(fg)
        .animation(DS.motion(.spring(response: 0.42, dampingFraction: 0.9), reduce: reduceMotion), value: hub.consent?.id)
        // opening: a gentle bounce · closing: a softer settle
        .animation(DS.motion(state.expanded ? .spring(response: 0.42, dampingFraction: 0.72) : .spring(response: 0.38, dampingFraction: 0.8), reduce: reduceMotion), value: state.expanded)
        .animation(DS.motion(.spring(response: 0.5, dampingFraction: 0.9), reduce: reduceMotion), value: state.welcome)
        .animation(DS.motion(.spring(response: 0.4, dampingFraction: 0.75), reduce: reduceMotion), value: live)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // Collapsed: live activities either side of the notch
    @ViewBuilder var compact: some View {
        let side = IslandMetrics.compactSide + 30
        HStack(spacing: 0) {
            Group {
                switch live {
                case .charging: Image(systemName: "bolt.fill").font(.system(size: 12)).foregroundStyle(.green)
                case .pods: Image(systemName: podsIcon).font(.system(size: 13))
                case .done: Image(systemName: "checkmark.circle.fill").font(.system(size: 14)).foregroundStyle(.green)
                        .transition(.scale.combined(with: .opacity))
                case .share:
                    // a progress ring around the arrow (the right side shows the live speed)
                    ZStack {
                        Circle().stroke(Brand.coral.opacity(0.25), lineWidth: 2)
                        Circle().trim(from: 0, to: max(0.02, hub.active?.progress ?? 0))
                            .stroke(Brand.coral, style: StrokeStyle(lineWidth: 2, lineCap: .round)).rotationEffect(.degrees(-90))
                        Image(systemName: hub.active?.state == .paused ? "pause.fill" : (hub.active?.direction == .outgoing ? "arrow.up" : "arrow.down"))
                            .font(.system(size: 8, weight: .bold)).foregroundStyle(Brand.coral)
                    }
                    .frame(width: 16, height: 16)
                    .animation(.linear(duration: 0.3), value: hub.active?.progress)
                case .none: EmptyView()
                }
            }
            .frame(width: side)
            Spacer(minLength: state.notchWidth)
            Group {
                switch live {
                case .charging: Text("\(power.level)%").font(.system(size: 11, weight: .semibold)).foregroundStyle(.green)
                case .pods: Text(airpods.device.map { "\(podsLevel($0))%" } ?? "").font(.system(size: 11, weight: .semibold))
                case .done: Text(hub.justFinished?.direction == .incoming ? "Saved" : "Sent")
                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(.green)
                case .share:
                    // live speed while moving ("34.6 MB/s"), the percentage until the speed is known
                    let t = hub.active
                    Text(t?.state == .paused ? "Paused" : t?.state == .waiting ? "…" : (t?.rateText.isEmpty == false ? t!.rateText : "\(Int((t?.progress ?? 0) * 100))%"))
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit()).foregroundStyle(Brand.coral)
                        .lineLimit(1).minimumScaleFactor(0.7).contentTransition(.numericText())
                case .none: EmptyView()
                }
            }
            .frame(width: side)
        }
        .frame(height: state.notchHeight)
        .opacity(live == .none ? 0 : 1)
    }

    // Expanded (hover)
    @ViewBuilder var expanded: some View {
        Group {
            if let c = hub.consent {
                ConsentCard(consent: c).padding(.top, state.notchHeight + 8).frame(maxHeight: .infinity, alignment: .top)
            } else {
                ZStack(alignment: .top) {
                    ears                                                         // date and time beside the notch
                    DevicesCard(power: power, airpods: airpods, galaxy: buds, collapse: { (NSApp.delegate as? AppDelegate)?.collapseIsland() })
                        .padding(.top, state.notchHeight + 8 + (hub.stripTransfer != nil ? IslandTransferStrip.height : 0))
                    // a file is arriving: its progress, Pause and Cancel sit at the top of the open island
                    if let t = hub.stripTransfer { IslandTransferStrip(t: t).padding(.top, state.notchHeight + 8).transition(.opacity) }
                }
                .frame(maxHeight: .infinity, alignment: .top)
                .clipped()
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
    }

    /// Date on the left of the notch, the time on the right.
    var ears: some View {
        TimelineView(.periodic(from: .now, by: 30)) { c in
            HStack(spacing: 0) {
                Text(c.date, format: .dateTime.weekday(.abbreviated).day().month(.abbreviated))
                    .frame(maxWidth: .infinity)
                Color.clear.frame(width: state.notchWidth)
                Text(c.date, format: .dateTime.hour().minute())
                    .frame(maxWidth: .infinity)
            }
            .font(.system(size: 11, weight: .semibold))
            .frame(height: state.notchHeight)
        }
    }

    var podsIcon: String { (airpods.device?.name ?? "").localizedCaseInsensitiveContains("buds") ? "earbuds" : "airpods" }
    func podsLevel(_ d: BTDevice) -> Int { d.single ?? min(d.left ?? d.right ?? 100, d.right ?? d.left ?? 100) }
    func podsText(_ d: BTDevice) -> String {
        var parts: [String] = []
        if let l = d.left { parts.append("L\(l)") }
        if let r = d.right { parts.append("R\(r)") }
        return parts.isEmpty ? "\(podsLevel(d))%" : parts.joined(separator: " ") + "%"
    }
}
