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
    /// Drawn at full size: the tiles use Control Center's own measurements (62 pt tiles, 34 pt icon circles).
    static let openScale: CGFloat = 1
    static func expandedWidth(notch: CGFloat) -> CGFloat { max(400, notch + 200) }
    /// Open island height: the Devices widget, just below the notch.
    static func expandedHeight(notch: CGFloat, strip: Bool = false) -> CGFloat {
        notch + 162 + (strip ? IslandTransferStrip.height : 0)      // battery tiles + 1 row of actions, + a file arriving (Pause / Cancel)
    }
}

// MARK: - Shape

/// The open island's outline, fitted to the camera notch: it runs down both sides of the notch, turns outward
/// along the bottom of the menu bar, then goes round the panel below. So the panel hangs from the notch itself,
/// with no black bar across the menu bar. Nothing is filled: each tile carries its own glass.
struct NotchOutline: Shape {
    var notchWidth: CGFloat
    var notchHeight: CGFloat
    var bottomRadius: CGFloat
    var ear: CGFloat
    var turn: CGFloat = 10         // the notch's bottom corner, where the line turns outward
    var gap: CGFloat = 1           // the line runs just outside the notch, so all of it shows next to the black
    var corner: CGFloat = 20       // the panel's top corners
    func path(in r: CGRect) -> Path {
        var p = Path()
        let mid = r.midX, n = notchWidth / 2 + gap, H = notchHeight
        let L = r.minX + ear, R = r.maxX - ear
        let br = min(bottomRadius, (r.maxY - H) / 2, (R - L) / 2), c = min(corner, (r.maxY - H) / 2)
        let turn = min(self.turn, H)
        // left: straight down beside the notch (the notch has no flare), out along the menu bar's bottom
        p.move(to: CGPoint(x: mid - n, y: r.minY))
        p.addLine(to: CGPoint(x: mid - n, y: H - turn))
        p.addQuadCurve(to: CGPoint(x: mid - n - turn, y: H), control: CGPoint(x: mid - n, y: H))
        p.addLine(to: CGPoint(x: L + c, y: H))
        p.addQuadCurve(to: CGPoint(x: L, y: H + c), control: CGPoint(x: L, y: H))
        // round the panel
        p.addLine(to: CGPoint(x: L, y: r.maxY - br))
        p.addQuadCurve(to: CGPoint(x: L + br, y: r.maxY), control: CGPoint(x: L, y: r.maxY))
        p.addLine(to: CGPoint(x: R - br, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: R, y: r.maxY - br), control: CGPoint(x: R, y: r.maxY))
        p.addLine(to: CGPoint(x: R, y: H + c))
        // right: back in along the menu bar's bottom and up the notch's other side
        p.addQuadCurve(to: CGPoint(x: R - c, y: H), control: CGPoint(x: R, y: H))
        p.addLine(to: CGPoint(x: mid + n + turn, y: H))
        p.addQuadCurve(to: CGPoint(x: mid + n, y: H - turn), control: CGPoint(x: mid + n, y: H))
        p.addLine(to: CGPoint(x: mid + n, y: r.minY))
        return p
    }
}


/// The open island's outline when it is attached to the top of the screen, like the Dynamic Island grown wide:
/// it starts at the screen's top edge with a small inward curve (the "ear"), runs down both sides and round the
/// bottom. No line along the top, so the island looks joined to the menu bar and the notch, not hung below it.
struct TopOutline: Shape {
    var bottomRadius: CGFloat
    var ear: CGFloat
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
        return p
    }
}

/// A strong behind-window frost for the menu bar strip, so the menu words behind it can't be read.
/// Uses the same see-through blur as the tiles (see TunedGlassView) on macOS 26+, the system blur before.
struct MenuStripFrost: View {
    var body: some View {
        if #available(macOS 26, *) { AppKitGlass(cornerRadius: 0, clear: true, controlCenter: true) }
        else { PieceBlur(cornerRadius: 0) }
    }
}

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
        return CGSize(width: w, height: IslandMetrics.expandedHeight(notch: state.notchHeight, strip: hub.stripTransfer != nil))
    }


    /// Liquid Glass looks like Control Center (white on dark glass) in both Light and Dark mode; Light forces a light look.
    /// The welcome card and the collapsed pill always sit on black, so they keep white text.
    var scheme: ColorScheme {
        if state.welcome || !state.expanded { return .dark }
        switch settings.theme {
        case .glass: return .dark          // like Control Center: white text on dark glass in Light and Dark mode
        case .light: return .light
        case .dark: return .dark
        }
    }
    /// No tint: Apple's own glass. "Dark" adds a little darkening; Background Blur off makes it less see-through.
    var glassTint: Color? {
        if state.welcome { return .black.opacity(0.15) }
        if settings.theme == .dark { return .black.opacity(0.35) }
        return settings.backgroundBlur ? nil : (scheme == .dark ? Color.black.opacity(0.45) : Color.white.opacity(0.55))
    }

    var body: some View {
        let shape = IslandShape(bottomRadius: state.expanded ? 40 : (state.welcome ? 24 : 10), ear: IslandMetrics.ear)
        let open = state.expanded || state.welcome
        ZStack(alignment: .top) {
            if open && !state.welcome {
                // the open island is an outline around Control Center-style tiles. Behind them, like Control Center
                // (its "ControlsBlur_Darken" layer), only a soft shade with no edge: on a white screen it keeps the
                // white text readable (Control Center itself darkens a white screen to about 85 % there). No blur.
                // the outline starts at the top of the screen (Lock Mac and Ring phone sit beside the notch, in the
                // menu bar strip), so the island looks joined to the top
                IslandShape(bottomRadius: 40, ear: IslandMetrics.ear)
                    .fill(Color.black.opacity(0.16))
                    .blur(radius: 16)
                // the menu bar strip beside the notch: frosted, so the menu words of the app in front ("Help" …)
                // don't show through behind Lock Mac and Ring phone. It fades out at its bottom edge (no hard bar).
                MenuStripFrost()
                    .frame(height: state.notchHeight + 6)
                    .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.7),
                                                 .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
                    .padding(.horizontal, IslandMetrics.ear + 1)
                    .frame(maxHeight: .infinity, alignment: .top)
                TopOutline(bottomRadius: 40, ear: IslandMetrics.ear)
                    .stroke(Color.white.opacity(scheme == .light ? 0.6 : 0.5), lineWidth: 1)
                    .padding(.horizontal, 0.5).padding(.bottom, 0.5)
            } else {
                GlassBackground(shape: shape, tint: glassTint)
            }
            // welcome card: black from the notch down, fading into the glass
            shape.fill(LinearGradient(colors: [.black, .black.opacity(0.6)], startPoint: .top, endPoint: .bottom))
                .opacity(state.welcome ? 1 : 0)
            // collapsed with nothing to show: solid black, one with the camera notch. With a live activity beside it
            // (charging, AirPods, a transfer) the notch stays black and the parts beside it are Control Center-style
            // glass, not a black bar across the menu bar (its top edge runs off the screen, so only the bottom is round)
            ZStack(alignment: .top) {
                if live != .none {
                    ControlGlass(cornerRadius: 12).padding(.horizontal, IslandMetrics.ear).padding(.top, -14)
                        .transition(.opacity)
                }
                IslandShape(bottomRadius: 10, ear: IslandMetrics.ear).fill(.black)
                    .frame(width: state.notchWidth + 2 * IslandMetrics.ear)
            }
            .opacity(open ? 0 : 1)
                // opening: the black goes at once (Control Center shows no dark box growing); closing: it comes back
                // only as the shape reaches the notch
                .animation(open ? .easeOut(duration: 0.05) : .easeIn(duration: 0.1).delay(0.06), value: open)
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
                        // like Control Center (measured from a 60 fps recording): opens in ~0.2 s from 90 % size,
                        // blurred to sharp, anchored at the top; closes in ~0.12 s with a slight shrink and blur
                        .transition(.asymmetric(
                            insertion: .modifier(active: CCAppear(on: false, scale: 0.9), identity: CCAppear(on: true, scale: 0.9))
                                .animation(.spring(response: 0.3, dampingFraction: 0.86).delay(0.04)),
                            removal: .modifier(active: CCAppear(on: false, scale: 0.96), identity: CCAppear(on: true, scale: 0.96))
                                .animation(.easeIn(duration: 0.12))))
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
        // (the open island used to pop here; Control Center opens without a bounce, so it no longer does)
        .foregroundStyle(.primary)
        .environment(\.colorScheme, scheme)
        .animation(DS.motion(.spring(response: 0.42, dampingFraction: 0.9), reduce: reduceMotion), value: hub.consent?.id)
        // opening: Control Center's quick, settled spring (no overshoot) · closing: a short ease-in, as measured
        .animation(DS.motion(state.expanded ? .spring(response: 0.3, dampingFraction: 0.86) : .easeIn(duration: 0.13), reduce: reduceMotion), value: state.expanded)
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
                    // Lock Mac and Ring phone: round buttons beside the notch, in the menu bar strip
                    NotchSideActions(notchWidth: state.notchWidth, notchHeight: state.notchHeight,
                                     collapse: { (NSApp.delegate as? AppDelegate)?.collapseIsland() })
                    DevicesCard(power: power, collapse: { (NSApp.delegate as? AppDelegate)?.collapseIsland() })
                        .padding(.top, state.notchHeight + 12 + (hub.stripTransfer != nil ? IslandTransferStrip.height : 0))
                    // a file is arriving: its progress, Pause and Cancel sit at the top of the open island
                    if let t = hub.stripTransfer { IslandTransferStrip(t: t).padding(.top, state.notchHeight + 12).transition(.opacity) }
                }
                .frame(maxHeight: .infinity, alignment: .top)
                .clipped()
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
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

/// The open island's appear / disappear, measured from Control Center: fade, scale from the top, blur to sharp.
struct CCAppear: ViewModifier {
    var on: Bool
    var scale: CGFloat
    func body(content: Content) -> some View {
        content
            .opacity(on ? 1 : 0)
            .scaleEffect(on ? 1 : scale, anchor: .top)
            .blur(radius: on ? 0 : 6)
    }
}
