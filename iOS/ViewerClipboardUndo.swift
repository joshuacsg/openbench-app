import SwiftUI

/// The viewer's side of undoing its own Copy to Mac. It never learns what was
/// on the Mac's clipboard.
@MainActor
final class ViewerClipboardUndo: ObservableObject {
    @Published private(set) var offer: UUID?
    private weak var companion: ViewerCompanion?
    private var expiry: Task<Void, Never>?

    func use(_ companion: ViewerCompanion) {
        guard self.companion !== companion else { return }
        self.companion = companion
        companion.onFeature(ClipboardUndoWire.feature) { [weak self] payload in
            guard let payload else { self?.dismiss(); return }
            if let reply = try? JSONDecoder().decode(ClipboardUndoWire.Reply.self, from: payload) { self?.receive(reply) }
        }
    }

    func undo() {
        // Refused over a stale picture, like any action. The offer stays.
        guard let offer, let companion, companion.acceptsInput() else { return }
        companion.send(ClipboardUndoWire.Request.restore(id: offer), to: ClipboardUndoWire.feature)
        dismiss()
    }

    func dismiss() {
        expiry?.cancel()
        offer = nil
    }

    private func receive(_ reply: ClipboardUndoWire.Reply) {
        switch reply {
        case .offer(let id, let seconds):
            dismiss()
            offer = id
            expiry = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(min(120, max(0, seconds)))) } catch { return }
                self?.offer = nil
            }
        case .withdrawn(let id):
            if offer == id { dismiss() }
        case .result(let id, let outcome):
            if offer == id { dismiss() }
            companion?.show(outcome.message)
        }
    }
}

struct ClipboardUndoBanner: View {
    let undo: () -> Void
    let dismiss: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let row = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
        row {
            Label("Copied to Mac", systemImage: "doc.on.clipboard").font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Button("Undo", action: undo).buttonStyle(.bordered)
            Button(action: dismiss) { Image(systemName: "xmark").padding(8).contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
        }
        .padding(.leading, 14).padding(.trailing, 6).padding(.vertical, 6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal, 12)
        .onAppear { UIAccessibility.post(notification: .announcement, argument: String(localized: "Copied to Mac")) }
    }
}
