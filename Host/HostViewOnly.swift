import SwiftUI

/// Tells a paired viewer when the owner blocks input, and refuses the paired
/// actions that would change this Mac. The engine enforces everything else.
@MainActor
final class HostViewOnly: HostFeature {
    static let name = "view-only"
    private struct Notice: Encodable { let blocked: Bool }

    private weak var companion: HostCompanion?
    private let engine: EngineControl
    private var reply: HostFeatureReply?

    init(engine: EngineControl, companion: HostCompanion) {
        (self.engine, self.companion) = (engine, companion)
        engine.viewerKey = { [weak companion] in companion?.pairingKey.map(ViewerAuth.key(pairing:)) }
        engine.onInputChange = { [weak self] blocked in self?.apply(blocked) }
        companion.onRevoke = { [weak engine] in engine?.revoke() }
        // Older pairings keep their setting. A new one starts protected.
        companion.onPairingCreated = { [weak engine] in
            if engine?.support?.viewerAuth == true { engine?.pairedOnly = true }
        }
        companion.blocksControl = engine.isBlocking
    }

    func attached(_ reply: HostFeatureReply) {
        self.reply = reply
        reply.send(Notice(blocked: engine.isBlocking))
    }

    func receive(_ payload: Data) {}
    func detached() { reply = nil }

    private func apply(_ blocked: Bool) {
        guard companion?.blocksControl != blocked else { return }
        companion?.blocksControl = blocked
        reply?.send(Notice(blocked: blocked))
    }
}

/// Sits directly under the Stream switch.
struct ViewOnlyControl: View {
    @ObservedObject var engine: EngineControl

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("View only", isOn: $engine.viewOnly)
                .toggleStyle(.switch)
                // It can always be turned off, or Stream would stay refused.
                .disabled(!supported && !engine.viewOnly)
            Text(caption)
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var supported: Bool { engine.support?.inputGate == true }

    private var caption: LocalizedStringKey {
        if engine.support != nil, !supported { return "View only needs a newer streaming engine." }
        switch engine.input {
        case .applying: return "Applying…"
        case .blocked: return "Input is blocked. Viewers that aren’t paired don’t see a notice."
        case .idle, .allowed: return "Viewers can see this Mac but can’t control it."
        }
    }
}

/// Sits with the pairing controls.
struct PairedOnlyControl: View {
    @ObservedObject var engine: EngineControl
    @ObservedObject var companion: HostCompanion

    var body: some View {
        if companion.enabled || engine.pairedOnly {
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Only paired viewers can connect", isOn: $engine.pairedOnly)
                    .toggleStyle(.switch)
                    .disabled(!supported && !engine.pairedOnly)
                Text(caption)
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var supported: Bool { engine.support?.viewerAuth == true }

    private var caption: LocalizedStringKey {
        if engine.support != nil, !supported { return "Needs a newer streaming engine." }
        if !companion.enabled { return "Pair a viewer first, or turn off Only paired viewers can connect." }
        return "FastPort Viewer for Mac and older versions of FastPort can’t connect while this is on. Changing it restarts the stream."
    }
}
