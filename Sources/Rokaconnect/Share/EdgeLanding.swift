import AppKit
import SwiftUI

// ─────────────────────────────────────────────────────────────────────────────
// The edge effect — the same look on the Mac and the phone (Android: EdgePortal in EdgeSend.kt).
// The phone sits next to the Mac's screen; files pass between the two screen edges that face each other:
//
//   hover(y:side:)  — something is held at an edge: a soft rainbow glow lights up that edge at that height, and the
//                     held item peeks in from just beyond it (with the Portal effect: the portal ring instead of the glow)
//   leave()         — the drag moved away: it fades
//   arrive(...)     — a file came in (saved on the Desktop): its picture comes OUT of the edge into the screen
//   depart(...)     — a file was sent from this edge: its picture goes INTO the edge and off the screen
//
// Smooth movement: the window covers the whole edge and never moves. Only the glow inside it slides to the new
// height, with a spring that picks up from wherever it is — so 10–20 height updates a second look like one glide.
//
// `y` is the height on the phone (0 top … 1 bottom); `side` is the Mac side the phone sits on ("right"/"left").
// ─────────────────────────────────────────────────────────────────────────────

final class EdgeLandingModel: ObservableObject {
    enum Phase { case hidden, hover, outside, inside, leaving }
    @Published var phase = Phase.hidden
    @Published var image: NSImage?
    @Published var title = ""
    @Published var subtitle = ""
    @Published var y: CGFloat = 300          // centre of the effect, points from the top of the window
    @Published var portal = false            // the Portal effect: the ring instead of the glow
    var left = false                         // the phone sits on the Mac's left: everything mirrors
}

final class EdgeLanding {
    /// The tile shown peeking while a photo is held at the phone's edge (its picture comes with the drop).
    static let tile: NSImage = {
        let img = NSImage(size: NSSize(width: 300, height: 300))
        img.lockFocus()
        NSGradient(colors: [NSColor(Brand.orange), NSColor(Brand.coral), NSColor(Brand.pink)])?.draw(in: NSRect(x: 0, y: 0, width: 300, height: 300), angle: -45)
        if let sym = NSImage(systemSymbolName: "photo.fill", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 110, weight: .semibold)) {
            let t = NSImage(size: sym.size); t.lockFocus(); NSColor.white.withAlphaComponent(0.9).set()
            NSRect(origin: .zero, size: sym.size).fill(); sym.draw(at: .zero, from: .zero, operation: .destinationIn, fraction: 1); t.unlockFocus()
            t.draw(at: NSPoint(x: (300 - t.size.width) / 2, y: (300 - t.size.height) / 2), from: .zero, operation: .sourceOver, fraction: 1)
        }
        img.unlockFocus()
        return img
    }()

    static let shared = EdgeLanding()
    private var panel: NSPanel?
    private let model = EdgeLandingModel()
    private var hideWork: DispatchWorkItem?
    private let width: CGFloat = 380

    /// Something is held at the edge: light it up (it stays while hovers keep coming).
    /// [peek]: something from the other device is being held at its edge — show it peeking in through this edge
    /// (a picture when there is one; Android keeps a dragged photo private until it's dropped, so a tile then).
    func hover(y: Double, side: String, peek: Bool = false) {
        DispatchQueue.main.async {
            guard self.model.phase == .hidden || self.model.phase == .hover else { return }
            let fresh = self.model.phase == .hidden
            if fresh { self.model.image = nil; self.model.portal = Settings.shared.fx == "portal" }
            if peek && self.model.image == nil { self.model.image = EdgeLanding.tile; self.model.title = ""; self.model.subtitle = "" }
            self.place(y: y, side: side, jump: fresh)
            if fresh { withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { self.model.phase = .hover } }
            self.hide(after: 4)                     // the other side stopped telling us: tidy up by itself
        }
    }

    /// The drag left the edge without a drop.
    func leave() {
        DispatchQueue.main.async { if self.model.phase == .hover { self.hide(after: 0) } }
    }

    /// A file came in through the edge (saved on the Desktop): out of the edge, into the screen.
    func arrive(_ file: URL, y: Double, side: String) {
        PortalLanding.thumbnail(file) { img in
            DispatchQueue.main.async {
                self.show(img, title: "On your Desktop", subtitle: file.lastPathComponent, y: y, side: side, from: .outside, to: .inside)
                if Settings.shared.haptics { NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now) }
            }
        }
    }

    /// Files were dropped on the edge and are on their way to the phone: into the edge, off the screen.
    func depart(_ file: URL, count: Int, to phone: String, y: Double, side: String) {
        PortalLanding.thumbnail(file) { img in
            DispatchQueue.main.async {
                let what = count == 1 ? file.lastPathComponent : "\(count) files"
                self.show(img, title: "To \(phone)", subtitle: what, y: y, side: side, from: .inside, to: .outside)
            }
        }
    }

    private func show(_ img: NSImage, title: String, subtitle: String, y: Double, side: String,
                      from: EdgeLandingModel.Phase, to: EdgeLandingModel.Phase) {
        hideWork?.cancel()
        let wasOpen = model.phase == .hover
        if !wasOpen { model.portal = Settings.shared.fx == "portal" }
        place(y: y, side: side, jump: !wasOpen)
        let wasPeeking = wasOpen && model.image != nil
        model.image = img; model.title = title; model.subtitle = subtitle
        if !(wasPeeking && to == .inside) {                      // a peeking item just carries on in
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) { model.phase = from }
        }
        // next frame: move through the edge
        DispatchQueue.main.async {
            withAnimation(to == .inside ? .spring(response: 0.55, dampingFraction: 0.72) : .easeIn(duration: 0.45)) { self.model.phase = to }
        }
        hide(after: to == .inside ? 3.2 : 1.6)
    }

    /// Puts the window along the whole screen edge (once), and the effect at the phone's height.
    /// [jump]: place it there at once (it just opened) instead of gliding from the last height.
    private func place(y: Double, side: String, jump: Bool) {
        guard let sc = NSScreen.main ?? NSScreen.screens.first else { return }
        let f = sc.visibleFrame
        model.left = side == "left"
        let frame = NSRect(x: model.left ? f.minX : f.maxX - width, y: f.minY, width: width, height: f.height)
        // phone height → Mac height, kept away from the very top and bottom (EdgeDrop.phoneY is the inverse)
        let target = f.height * (0.12 + 0.76 * min(max(y.isFinite ? y : 0.5, 0), 1))
        if jump { var t = Transaction(); t.disablesAnimations = true; withTransaction(t) { model.y = target } }
        else { model.y = target }                                // the view glides there (see .animation on y)
        if let p = panel {
            if p.frame != frame { p.setFrame(frame, display: true) }
            if !p.isVisible { p.orderFrontRegardless() }
            return
        }
        let p = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = false
        p.ignoresMouseEvents = true; p.level = .screenSaver
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        p.contentView = NSHostingView(rootView: EdgeLandingView(model: model))
        p.orderFrontRegardless()
        panel = p
    }

    #if DEBUG   // test aid: a picture of the effect as it is now
    @MainActor func debugSnapshot(_ path: String) {
        let h = panel?.frame.height ?? 900
        let r = ImageRenderer(content: ZStack(alignment: .trailing) {      // on a plain dark desktop, so the light blends as on screen
            LinearGradient(colors: [Color(red: 0.09, green: 0.10, blue: 0.27), Color(red: 0.25, green: 0.13, blue: 0.33)], startPoint: .topLeading, endPoint: .bottomTrailing)
            EdgeLandingView(model: model).frame(width: width, height: h)
        }.frame(width: 700, height: h))
        r.scale = 2                                    // Retina-sharp
        if let tiff = r.nsImage?.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) {
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
    }
    #endif

    private func hide(after secs: Double) {
        hideWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            withAnimation(.easeIn(duration: 0.3)) { self.model.phase = .leaving }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                guard self.model.phase == .leaving else { return }
                self.model.phase = .hidden; self.model.image = nil
                self.panel?.orderOut(nil); self.panel = nil
            }
        }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + secs, execute: w)
    }
}

/// The soft rainbow light along the screen edge while something is held there: pastel colours that slowly drift,
/// brightest at the edge and fading into the screen and towards the top and bottom.
struct EdgeGlow: View {
    let left: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drift = false
    var body: some View {
        let colors: [Color] = [
            Color(red: 1.0, green: 0.62, blue: 0.80), Color(red: 1.0, green: 0.80, blue: 0.55),
            Color(red: 0.62, green: 0.95, blue: 0.78), Color(red: 0.55, green: 0.80, blue: 1.0),
            Color(red: 0.78, green: 0.66, blue: 1.0), Color(red: 1.0, green: 0.62, blue: 0.80),
        ]
        ZStack {
            // the colour, twice as tall as the glow, sliding slowly up and down: the colours drift along the edge
            LinearGradient(colors: colors + colors.dropFirst(), startPoint: .top, endPoint: .bottom)
                .frame(height: 920)
                .offset(y: drift ? -230 : 230)
            // a brighter core hugging the edge
            LinearGradient(colors: [.white.opacity(0.75), .clear], startPoint: left ? .leading : .trailing, endPoint: left ? .trailing : .leading)
                .frame(width: 60).frame(maxWidth: .infinity, alignment: left ? .leading : .trailing)
                .blendMode(.plusLighter)
        }
        .frame(width: 170, height: 460)
        // fade: strongest at the edge, gone 170 pt in; strongest at the middle height, gone at the top and bottom
        .mask(
            Ellipse().fill(.white)
                .frame(width: 300, height: 360)                  // with the blur, still inside the 460 pt: no hard top or bottom
                .offset(x: left ? -150 : 150)
                .blur(radius: 34)
        )
        .clipped()
        .drawingGroup()                                           // drawn once per frame on the GPU, as one picture
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 3.2).repeatForever(autoreverses: true)) { drift = true }
        }
    }
}

/// The effect at the screen edge, and the picture passing through it.
struct EdgeLandingView: View {
    @ObservedObject var model: EdgeLandingModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var open: Bool { model.phase != .hidden && model.phase != .leaving }
    var inside: Bool { model.phase == .inside }
    var peeking: Bool { model.phase == .hover }
    /// +1 when the phone is on the right (the effect is on the right edge), −1 on the left.
    var dir: CGFloat { model.left ? -1 : 1 }
    var edge: Alignment { model.left ? .leading : .trailing }

    var body: some View {
        ZStack(alignment: model.left ? .topLeading : .topTrailing) {
            Color.clear
            effect
                // exactly the window's width, lined up with the screen edge: the ring (wider than this) and the
                // picture are measured from the edge, so "offset 0" really is the edge
                .frame(width: 380, height: 470, alignment: edge)
                .offset(y: model.y - 235)
                // the glide to a new height: a spring that carries on from its current speed, so it never jerks
                .animation(.interactiveSpring(response: 0.32, dampingFraction: 0.86), value: model.y)
        }
    }

    private var effect: some View {
        ZStack(alignment: edge) {
            if model.portal {
                // half of the spinning portal ring: its centre sits on the screen edge, the other half is "in" the phone
                TimelineView(.animation(paused: reduceMotion || !open)) { tl in
                    PortalRing(spin: tl.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3600) * 245)
                }
                .frame(width: 440, height: 440)
                .offset(x: dir * 220)
                .scaleEffect(open ? 1 : 0.01)
                .opacity(open ? 1 : 0)
            } else {
                EdgeGlow(left: model.left)
                    .opacity(open ? 1 : 0)
                    .scaleEffect(x: 1, y: open ? 1 : 0.4)
            }
            if let img = model.image { card(img) }
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: open)
    }

    /// The picture. Peeking = only its inner strip shows past the edge (held, not dropped yet) · inside = resting
    /// next to the edge with its name · outside = gone beyond the edge.
    private func card(_ img: NSImage) -> some View {
        Image(nsImage: img).resizable().scaledToFill()
            .frame(width: 150, height: 150)
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(.white.opacity(0.7), lineWidth: 2))
            .shadow(color: .black.opacity(0.45), radius: 18, y: 8)
            // the name sits under the picture without changing its size (so the offsets below stay exact)
            .overlay(alignment: .bottom) {
                VStack(spacing: 1) {
                    Text(model.title).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
                    Text(model.subtitle).font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.65))
                        .lineLimit(1).truncationMode(.middle).frame(maxWidth: 170)
                }
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Capsule().fill(.black.opacity(0.55)))
                .fixedSize()
                .offset(y: 44)
                .opacity(inside ? 1 : 0)
            }
            .rotationEffect(.degrees(inside || peeking || reduceMotion ? 0 : Double(8 * dir)))
            // offset 0 = the picture's outer side on the edge. Peeking: 112 pt wide, about 44 pt of it shows.
            .scaleEffect(inside ? 1 : (peeking ? 0.75 : 0.4))
            .offset(x: inside || reduceMotion ? -dir * 60 : (peeking ? dir * 87 : dir * 230))
            .opacity(model.phase == .leaving ? 0 : 1)
    }
}
