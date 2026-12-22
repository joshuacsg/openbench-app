import Combine
import CoreGraphics
import Foundation

/// Runs the hidden priority trial for one viewer session. See StreamPriority.
/// Without the launch argument it never sends or publishes anything.
@MainActor
final class StreamPriorityControl: ObservableObject {
    @Published private(set) var choice = StreamPriority.automatic
    /// The Mac can keep a preset out of its own settings.
    @Published private(set) var supported = false
    @Published private(set) var requestedEdge: UInt32?
    /// A size change takes a moment. Say nothing about the size until then.
    @Published private(set) var settled = false

    let isTrial: Bool
    private let defaults: UserDefaults
    private var session = StreamPrioritySession()
    /// False if the message couldn't leave.
    private var tellMac: (StreamPriorityMessage) -> Bool = { _ in false }
    /// Sends to the stream, and to a monitor's stream if there is one. `lasting`
    /// also covers a monitor that reconnects.
    private var apply: (_ settings: StreamSettings, _ lasting: Bool) -> Void = { _, _ in }
    private var asked: StreamPriorityMessage?
    private var answering: Task<Void, Never>?
    private var settling: Task<Void, Never>?
    fileprivate var watching: AnyCancellable?

    /// How long the Mac has to answer, and a new size to arrive.
    private let patience: Duration

    init(isTrial: Bool = StreamPriority.isTrial(), defaults: UserDefaults = .standard,
         patience: Duration = .seconds(5)) {
        self.isTrial = isTrial
        self.defaults = defaults
        self.patience = patience
    }

    /// Automatic always works. A preset needs the Mac's promise first.
    var isOffered: Bool { isTrial && (supported || choice != .automatic) }
    func canChoose(_ next: StreamPriority) -> Bool { next == .automatic || supported }

    func use(tellMac: @escaping (StreamPriorityMessage) -> Bool,
             apply: @escaping (_ settings: StreamSettings, _ lasting: Bool) -> Void) {
        self.tellMac = tellMac
        self.apply = apply
    }

    func choose(_ next: StreamPriority) {
        guard isTrial, next != choice, canChoose(next) else { return }
        let applied = session.applied
        change(to: next)
        if next == .automatic {
            if applied { apply(user, false) }
            _ = tellMac(StreamPriorityMessage(active: false))
        } else { askMac() }
    }

    /// The person set a size or rate by hand. That is sent on its own.
    func settingsEdited() {
        guard choice != .automatic else { return }
        change(to: .automatic)
        _ = tellMac(StreamPriorityMessage(active: false))
    }

    func supportChanged(_ supported: Bool) {
        guard isTrial else { return }
        self.supported = supported
        // The Mac forgets a preset that isn't repeated. After a reconnect the
        // stream also needs it again, because it started with the Mac's settings.
        if supported, choice != .automatic { askMac() }
    }

    /// For `StreamSession.storesWelcome`.
    func welcome(fps: Int, maxDimension: Int) -> Bool {
        guard isTrial else { return true }
        let stores = session.stores(fps: UInt32(clamping: fps), maxDimension: UInt32(clamping: maxDimension))
        applyIfDue()
        return stores
    }

    func connected() {
        guard isTrial else { return }
        session.connected()
        requestedEdge = nil
        unsettle()
    }

    /// A session the person ended. The next one starts at Automatic.
    func ended() {
        guard choice != .automatic else { return }
        change(to: .automatic)
        _ = tellMac(StreamPriorityMessage(active: false))
    }

    func answered(_ payload: Data?) {
        guard let payload, let message = try? JSONDecoder().decode(StreamPriorityMessage.self, from: payload),
              let asked, message == asked else { return }
        self.asked = nil
        answering?.cancel()
        session.macAgreed()
        applyIfDue()
    }

    /// "Text · 1920 × 1200 · 20 fps" while a preset runs.
    func detail(picture: CGSize, fps: Double) -> String? {
        requestedEdge == nil ? nil : choice.detail(picture: picture, fps: Int(fps))
    }

    func isReduced(picture: CGSize, display: CGSize?) -> Bool {
        guard settled, let requestedEdge else { return false }
        return StreamPriority.isReduced(picture: picture, requested: requestedEdge, display: display)
    }

    /// The same keys and defaults as StreamSettingsView.
    private var user: StreamSettings {
        func stored(_ key: String, _ fallback: Int) -> UInt32 {
            UInt32(clamping: defaults.object(forKey: key) as? Int ?? fallback)
        }
        return StreamSettings(fps: stored("stream.fps", 30), bitrateKbps: stored("stream.bitrateKbps", 5_000),
                              maxDimension: stored("stream.maxDimension", 1920))
    }

    private func change(to next: StreamPriority) {
        session.choose(next)
        choice = next
        asked = nil
        answering?.cancel()
        requestedEdge = nil
        unsettle()
    }

    private func askMac() {
        let settings = choice.settings(for: user)
        let message = StreamPriorityMessage(active: true, fps: settings.fps, maxDimension: settings.maxDimension)
        asked = message
        answering?.cancel()
        guard tellMac(message) else { choose(.automatic); return }
        answering = Task { [weak self, patience] in
            do { try await Task.sleep(for: patience) } catch { return }
            self?.choose(.automatic)
        }
    }

    private func applyIfDue() {
        guard let settings = session.due(user: user) else { return }
        apply(settings, true)
        requestedEdge = settings.maxDimension
        unsettle()
        settling = Task { [weak self, patience] in
            do { try await Task.sleep(for: patience) } catch { return }
            self?.settled = true
        }
    }

    private func unsettle() {
        settling?.cancel()
        if settled { settled = false }
    }
}

#if canImport(UIKit)
import SwiftUI

/// The gear menu's section. The trial's launch argument decides if it exists.
struct StreamPrioritySection: View {
    @ObservedObject var control: StreamPriorityControl

    var body: some View {
        if control.isOffered {
            Section("Priority") {
                ForEach(StreamPriority.allCases) { option in
                    Button { control.choose(option) } label: {
                        HStack {
                            Text(verbatim: option.title)
                            if control.choice == option { Image(systemName: "checkmark") }
                        }
                    }
                    .disabled(!control.canChoose(option))
                }
                // Menus drop section footers. A plain text row stays readable.
                Text("Applies now and stays for this session. The connection can still reduce detail.")
            }
        }
    }
}

private struct StreamPriorityTrial: ViewModifier {
    let control: StreamPriorityControl
    @ObservedObject var companion: ViewerCompanion
    let session: StreamSession
    let external: ExternalDisplayController

    func body(content: Content) -> some View {
        content
            .onAppear {
                guard control.isTrial else { return }
                control.use(tellMac: { [weak companion] in
                    companion?.send($0, to: StreamPriorityMessage.feature) ?? false
                }, apply: { [weak session, weak external] settings, lasting in
                    session?.sendControl(.setStreamSettings(fps: settings.fps, bitrateKbps: settings.bitrateKbps,
                                                            maxDimension: settings.maxDimension))
                    external?.temporarySettings = lasting
                        ? (settings.fps, settings.bitrateKbps, settings.maxDimension) : nil
                    external?.applyStreamSettings(fps: settings.fps, bitrateKbps: settings.bitrateKbps,
                                                  maxDimension: settings.maxDimension)
                })
                companion.onFeature(StreamPriorityMessage.feature) { [weak control] in control?.answered($0) }
                session.storesWelcome = { [weak control] in control?.welcome(fps: $0, maxDimension: $1) ?? true }
                guard control.watching == nil else { return }
                control.watching = session.$state.removeDuplicates().sink { [weak control, weak external] state in
                    switch state {
                    case .connected: control?.connected()
                    case .disconnected:
                        control?.ended()
                        external?.temporarySettings = nil
                    case .connecting, .failed: break
                    }
                }
            }
            .onChange(of: companion.supports(StreamPriorityMessage.feature)) { _, supported in
                control.supportChanged(supported)
            }
    }
}

extension View {
    func streamPriorityTrial(_ control: StreamPriorityControl, companion: ViewerCompanion, session: StreamSession,
                             external: ExternalDisplayController) -> some View {
        modifier(StreamPriorityTrial(control: control, companion: companion, session: session, external: external))
    }
}
#endif
