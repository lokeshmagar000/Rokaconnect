import SwiftUI
import AppKit

extension Notification.Name { static let openPortalPage = Notification.Name("rokaconnect.openPortalPage") }

/// Glass capsule button used across the share UI.
struct GlassPill: View {
    let title: String
    var icon: String? = nil
    var prominent = false
    let action: () -> Void
    var label: some View {
        HStack(spacing: 6) {
            if let icon { Image(systemName: icon).font(.system(size: 11, weight: .semibold)) }
            Text(title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
        }
    }
    @State private var hover = false
    var body: some View {
        // main action: the brand gradient with dark text · others: a raised warm capsule (like the Android app)
        Button(action: action) {
            label.foregroundStyle(prominent ? Brand.onAccent : Brand.ink)
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background(Capsule().fill(prominent ? AnyShapeStyle(Brand.gradient) : AnyShapeStyle(Brand.raised)))
                .overlay(Capsule().stroke(Brand.ink.opacity(hover ? 0.18 : 0.06), lineWidth: 1))
                .contentShape(Capsule())
                .scaleEffect(hover ? 1.03 : 1)
        }
        .buttonStyle(.plain)
        .onHover { h in withAnimation(.spring(response: 0.25, dampingFraction: 0.75)) { hover = h } }
    }
}

// MARK: - Island cards

struct ConsentCard: View {
    let consent: TransferHub.Consent
    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: "candybarphone").font(.system(size: 22)).frame(width: 40, height: 40).glass(Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(consent.peer) is sharing").font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Text(consent.title).font(.system(size: 12)).opacity(0.7).lineLimit(1)
                }
                Spacer(minLength: 0)
                if !consent.pin.isEmpty {
                    VStack(spacing: 0) {
                        Text("PIN").font(.system(size: 9, weight: .semibold)).opacity(0.55)
                        Text(consent.pin).font(.system(size: 15, weight: .bold).monospacedDigit())
                    }
                }
            }
            HStack(spacing: 10) {
                GlassPill(title: "Decline") { TransferHub.shared.answer(consent.id, false) }
                GlassPill(title: "Accept", icon: "arrow.down", prominent: true) { TransferHub.shared.answer(consent.id, true) }
            }
        }
    }
}

// MARK: - Settings: Portal hub

struct ShareHubSection: View {
    @ObservedObject var s = Settings.shared
    @ObservedObject var hub = TransferHub.shared

    var body: some View {
        SectionLabel("Phones with the Rokaconnect app")
        Card {
            if hub.onlinePhones.isEmpty {
                Text("No phone connected. Open the Rokaconnect app on your phone (same Wi-Fi).").font(.system(size: 11.5)).opacity(0.6)
            }
            ForEach(hub.onlinePhones) { p in
                HStack {
                    Label(p.name, systemImage: p.platform == "android" ? "candybarphone" : "iphone").font(.system(size: 12.5, weight: .medium))
                    Spacer()
                    GlassPill(title: "Send files…", icon: "arrow.up", prominent: true) { hub.pickFiles { hub.sendToPhone($0, p) } }
                }
            }
        }
        Card { ToggleRow(title: "Sync clipboard automatically", on: $s.autoClipboard) }
        Caption("Files go straight to the phone and save in Downloads/Rokaconnect on the phone, no tapping needed. Or drag files to the screen edge on the phone's side: they go through to the phone. With clipboard sync on, anything you copy on the Mac appears on the phone within a few seconds, and Copy on the phone lands on the Mac.")

        SectionLabel("Android — Quick Share")
        Card {
            ToggleRow(title: "Visible to Android phones", on: $s.androidShare)
            ToggleRow(title: "Accept without asking", on: $s.autoAcceptShares)
            if s.androidShare {
                if hub.androidPeers.isEmpty {
                    Text("No Android phones nearby right now").font(.system(size: 11)).opacity(0.55)
                } else {
                    ForEach(hub.androidPeers) { p in
                        HStack {
                            Label(p.name, systemImage: "candybarphone").font(.system(size: 12.5, weight: .medium))
                            Spacer()
                            GlassPill(title: "Send files…", icon: "arrow.up") { hub.pickFiles { NearbyShare.shared.send($0, to: p) } }
                        }
                    }
                }
            }
        }
        Caption("Receive: on Android tap Share → Quick Share and pick “\(Host.current().localizedName ?? "this Mac")”, and files arrive straight away (turn off “Accept without asking” to approve each one in the island). Send: open Quick Share on the phone (or set it to Everyone) so it appears above. Both need the same Wi-Fi.")
    }
}

struct TransferHistory: View {
    @ObservedObject var hub = TransferHub.shared
    var body: some View {
        SectionLabel("Recent transfers")
        Card {
            if hub.transfers.isEmpty {
                Text("Nothing yet").font(.system(size: 11.5)).opacity(0.55)
            }
            ForEach(hub.transfers.prefix(12)) { t in
                HStack(spacing: 10) {
                    Image(systemName: t.icon).font(.system(size: 13)).frame(width: 26, height: 26).glass(Circle())
                    VStack(alignment: .leading, spacing: 2) {
                        Text(t.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                        Text("\(t.direction == .incoming ? "From" : "To") \(t.peer) · \(t.channel.rawValue) · \(stateText(t))")
                            .font(.system(size: 10.5)).opacity(0.6).lineLimit(1)
                        if t.state == .active || t.state == .paused { ProgressView(value: t.progress).progressViewStyle(.linear).tint(.white).controlSize(.small) }
                    }
                    Spacer()
                    if t.tid != nil, t.state == .active || t.state == .waiting || t.state == .paused { TransferControlButtons(t: t, size: 26) }
                    if let f = t.files.first {
                        Button { NSWorkspace.shared.activateFileViewerSelecting(t.files) } label: { Image(systemName: "magnifyingglass.circle.fill").font(.system(size: 16)).opacity(0.7) }
                            .buttonStyle(.plain).help("Show \(f.lastPathComponent) in Finder")
                    }
                }
            }
        }
    }
    func stateText(_ t: TransferHub.Transfer) -> String {
        switch t.state {
        case .waiting: "Waiting"
        case .active: "\(Int(t.progress * 100))%" + (t.rateText.isEmpty ? "" : " · \(t.rateText)")
        case .paused: (t.note.isEmpty ? "Paused" : t.note) + " · \(Int(t.progress * 100))%"
        case .done: t.date.formatted(date: .omitted, time: .shortened)
        case .failed(let m): m
        case .declined: "Declined"
        }
    }
}
