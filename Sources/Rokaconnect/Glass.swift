import SwiftUI
import AppKit

/// One glass surface: Apple's real Liquid Glass on macOS 26+, frosted `.ultraThinMaterial` on older
/// macOS, and a solid surface when the user turns on "Reduce transparency" in Accessibility.
struct GlassBackground<S: Shape>: View {
    var shape: S
    var tint: Color? = nil
    var clear = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var body: some View {
        if reduceTransparency {
            shape.fill(Color(white: 0.14)).overlay(shape.fill(tint ?? .clear))      // solid, readable
        } else if #available(macOS 26, *) {
            Color.clear.glassEffect(glass, in: shape)                               // real Liquid Glass
        } else {
            shape.fill(.ultraThinMaterial).overlay(shape.fill(tint ?? .clear))     // older macOS
        }
    }
    @available(macOS 26, *)
    private var glass: Glass {
        var g: Glass = clear ? .clear : .regular
        if let tint { g = g.tint(tint) }
        return g
    }
}

extension View {
    func glass<S: Shape>(_ shape: S, tint: Color? = nil, clear: Bool = false) -> some View {
        background(GlassBackground(shape: shape, tint: tint, clear: clear))
    }
    /// Window-level backdrop only needed before macOS 26 (newer systems get a real glass window).
    @ViewBuilder func legacyWindowGlass() -> some View {
        if #available(macOS 26, *) { self }
        else { background(ZStack { GlassBlur(material: .hudWindow); Color.black.opacity(0.2) }.ignoresSafeArea()) }
    }
}

/// A transparent window whose whole background is Liquid Glass.
func makeGlassWindow<V: View>(_ root: V, title: String) -> NSWindow {
    let host = NSHostingView(rootView: root)
    let w = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                     styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
    w.title = title
    w.titlebarAppearsTransparent = true; w.titleVisibility = .hidden
    w.isOpaque = false; w.backgroundColor = .clear
    w.appearance = NSAppearance(named: .darkAqua)
    w.isMovableByWindowBackground = true
    w.isReleasedWhenClosed = false
    if #available(macOS 26, *) {
        let g = NSGlassEffectView()
        g.cornerRadius = 18
        g.style = .regular
        g.tintColor = NSColor.black.withAlphaComponent(0.18)
        g.contentView = host
        w.contentView = g
    } else {
        w.contentView = host
    }
    return w
}

/// Apple's own AppKit Liquid Glass (macOS 26+), the kind Control Center uses: it sees through to the desktop
/// behind the window. (SwiftUI's glass in this borderless panel only saw the panel itself and looked flat grey.)
@available(macOS 26, *)
struct AppKitGlass: NSViewRepresentable {
    var cornerRadius: CGFloat
    var tint: NSColor? = nil
    var clear = false                 // .clear: the see-through glass Control Center's tiles use
    var controlCenter = false         // tune the glass like Control Center's tiles (see TunedGlassView)
    func makeNSView(context: Context) -> TunedGlassView {
        let v = TunedGlassView()
        updateNSView(v, context: context)
        return v
    }
    func updateNSView(_ v: TunedGlassView, context: Context) {
        v.cornerRadius = cornerRadius; v.tintColor = tint; v.style = clear ? .clear : .regular
        v.tuned = controlCenter; v.needsLayout = true
    }
}

/// Apple's glass, tuned like Control Center's tiles. The clear glass only blurs a little (radius 5), so the desktop
/// shows through sharp; Control Center's tiles are frosted. Its glass filter ("glassBackground") is given a stronger
/// blur and a darker face, values measured side by side with Control Center on the same wallpaper. AppKit rebuilds
/// its layers now and then, so the values are set again after every layout. Only a filter that really has these
/// settings is touched: if a future macOS changes them, nothing is changed and Apple's normal glass stays.
@available(macOS 26, *)
final class TunedGlassView: NSGlassEffectView {
    var tuned = false
    static let settings: [String: Double] = [
        "inputBlurRadius": 24,                    // Apple's clear glass: 5
        "inputFaceColorMatrixWhite": 0.9,         // Apple's: 0.95
        "inputFaceColorMatrixBlack": 0.05,        // 0.2
        "inputFaceColorMatrixSaturation": 1.1,    // 1: the colours behind glow a little more
    ]
    override func layout() { super.layout(); if tuned { tune(layer) } }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if tuned { DispatchQueue.main.async { self.tune(self.layer) } } }
    private func tune(_ l: CALayer?) {
        guard let l else { return }
        for f in (l.filters as? [NSObject]) ?? [] where (f.value(forKey: "name") as? String) == "glassBackground" {
            guard f.responds(to: Selector(("inputKeys"))),
                  let keys = f.perform(Selector(("inputKeys")))?.takeUnretainedValue() as? [String] else { continue }
            for (k, v) in Self.settings where keys.contains(k) { l.setValue(v, forKeyPath: "filters.glassBackground.\(k)") }
        }
        l.sublayers?.forEach { tune($0) }
    }
}

/// One Control Center-style piece of glass (a tile or an icon circle), matched against a real Control Center
/// capture on the same wallpaper. Control Center's own binary names its layers ControlsBlur_MaskedBlur and
/// ControlsBlur_Darken, so each piece is: a blue tint, Apple's own glass tuned like Control Center's (frosted, with
/// its real edge refraction) and a bright rim. Nothing is drawn outside the piece.
/// `light` (Light theme) swaps the blue-grey tint for a white one.
struct ControlGlass: View {
    var cornerRadius: CGFloat
    var light = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        ZStack {
            if reduceTransparency {
                shape.fill(light ? Color(white: 0.92) : Color(white: 0.16))        // solid, readable
            } else {
                if #available(macOS 26, *) {
                    // Apple's own glass, tuned like Control Center's tiles (neutral: the colour comes from what is behind)
                    shape.fill(light ? Color.white.opacity(0.45) : Color.black.opacity(0.04))
                    AppKitGlass(cornerRadius: cornerRadius, clear: true, controlCenter: true)
                    // Control Center's glow: a soft band of light just inside the rim, as if the glass edge lit up
                    shape.strokeBorder(.white.opacity(0.24), lineWidth: 8).blur(radius: 5).clipShape(shape)
                } else {
                    // older macOS: a strong blur, the tint, and a soft light just inside the edge
                    PieceBlur(cornerRadius: cornerRadius)
                    shape.fill(light ? Color.white.opacity(0.45) : Color(red: 0.3, green: 0.45, blue: 0.7).opacity(0.42))
                    shape.strokeBorder(.white.opacity(0.25), lineWidth: 7).blur(radius: 5).clipShape(shape)
                    shape.strokeBorder(.black.opacity(0.18), lineWidth: 1).padding(1.3)
                }
            }
        }
        // a faint halo just outside the rim, so the edge seems to glow onto what is behind
        .background(shape.stroke(.white.opacity(reduceTransparency ? 0 : 0.22), lineWidth: 2).blur(radius: 2.5))
        // the rim: thin, brightest at the top-left and bottom-right corners, where Control Center's glass catches light
        .overlay(shape.strokeBorder(LinearGradient(stops: [.init(color: .white.opacity(0.95), location: 0),
                                                           .init(color: .white.opacity(0.6), location: 0.4),
                                                           .init(color: .white.opacity(0.6), location: 0.6),
                                                           .init(color: .white.opacity(0.85), location: 1)],
                                                   startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1.4))
    }
}

/// A behind-window blur rounded by its own layer (a SwiftUI clip on an AppKit view can leave it drawing flat).
/// The system blur is too soft next to Control Center's (radius 30), so its blur is raised to 45 and its colour
/// boost lowered, values measured side by side with Control Center on the same wallpaper.
struct PieceBlur: NSViewRepresentable {
    var cornerRadius: CGFloat
    func makeNSView(context: Context) -> StrongBlurView {
        let v = StrongBlurView()
        v.material = .fullScreenUI; v.blendingMode = .behindWindow; v.state = .active
        v.appearance = NSAppearance(named: .darkAqua)
        v.wantsLayer = true; v.layer?.cornerCurve = .continuous; v.layer?.masksToBounds = true
        updateNSView(v, context: context)
        return v
    }
    func updateNSView(_ v: StrongBlurView, context: Context) { v.layer?.cornerRadius = cornerRadius; v.needsLayout = true }
}

/// A visual-effect view whose blur is stronger than the system's own. AppKit rebuilds its layers now and then, so the
/// values are set again after every layout. Only a layer that really has these filters is touched: if a future macOS
/// names them differently, nothing is changed and the normal system blur stays.
final class StrongBlurView: NSVisualEffectView {
    static let blurRadius = 45.0, saturation = 1.4
    override func layout() { super.layout(); tune(layer) }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); DispatchQueue.main.async { self.tune(self.layer) } }
    private func tune(_ l: CALayer?) {
        guard let l else { return }
        let names = (l.filters as? [NSObject])?.compactMap { $0.value(forKey: "name") as? String } ?? []
        if names.contains("gaussianBlur") { l.setValue(Self.blurRadius, forKeyPath: "filters.gaussianBlur.inputRadius") }
        if names.contains("colorSaturate") { l.setValue(Self.saturation, forKeyPath: "filters.colorSaturate.inputAmount") }
        l.sublayers?.forEach { tune($0) }
    }
}

