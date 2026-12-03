import SwiftUI
import AppKit

/// Pause / resume and cancel for a file that is arriving from a phone. Used in the open island and in Settings → Recent transfers.
struct TransferControlButtons: View {
    let t: TransferHub.Transfer
    var size: CGFloat = 30
    var hub = TransferHub.shared

    private var paused: Bool { t.state == .paused }
    var body: some View {
        HStack(spacing: 8) {
            round(paused ? "play.fill" : "pause.fill", help: paused ? "Resume" : "Pause") { paused ? hub.resume(t.id) : hub.pause(t.id) }
            round("xmark", help: "Cancel") { hub.cancel(t.id) }
        }
    }
    private func round(_ icon: String, help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: size * 0.4, weight: .bold))
                .frame(width: size, height: size)
                .background(Circle().fill(Color.white.opacity(0.14)))
                .overlay(Circle().stroke(Color.white.opacity(0.1), lineWidth: 1))
                .contentShape(Circle())
        }
        .buttonStyle(.plain).help(help)
    }
}

/// The top of the open island while a file is arriving: name, progress, speed — and Pause / Cancel.
struct IslandTransferStrip: View {
    let t: TransferHub.Transfer
    static let height: CGFloat = 58

    var subtitle: String {
        if t.state == .paused { return t.note.isEmpty ? "Paused · \(Int(t.progress * 100))%" : "\(t.note) · \(Int(t.progress * 100))%" }
        if t.state == .waiting { return t.note.isEmpty ? "Waiting…" : t.note }
        return "\(Int(t.progress * 100))%" + (t.rateText.isEmpty ? "" : " · \(t.rateText)")
    }

    var body: some View {
        HStack(spacing: 11) {
            ZStack {
                Circle().stroke(Brand.coral.opacity(0.25), lineWidth: 3)
                Circle().trim(from: 0, to: max(0.02, t.progress)).stroke(Brand.coral, style: StrokeStyle(lineWidth: 3, lineCap: .round)).rotationEffect(.degrees(-90))
                Image(systemName: t.state == .paused ? "pause.fill" : (t.direction == .outgoing ? "arrow.up" : "arrow.down"))
                    .font(.system(size: 10, weight: .bold)).foregroundStyle(Brand.coral)
            }
            .frame(width: 30, height: 30)
            .animation(.linear(duration: 0.3), value: t.progress)
            VStack(alignment: .leading, spacing: 2) {
                Text(t.title).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                Text(subtitle).font(.system(size: 11, weight: .medium).monospacedDigit()).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
            }
            Spacer(minLength: 4)
            TransferControlButtons(t: t)
        }
        .padding(.horizontal, 12)
        .frame(height: Self.height - 8)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.white.opacity(0.08)))
        .padding(.bottom, 8)
    }
}
