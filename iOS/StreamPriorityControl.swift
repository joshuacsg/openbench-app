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
    /// Sends a preset to the stream and to a monitor's, which keeps it when it
    /// reconnects.
    private var apply: (_ preset: StreamSettings) -> Void = { _ in }
    /// Gives a monitor with a preset the person's settings back. The stream gets
    /// them only if a preset still runs there.
    private var restore: (_ user: StreamSettings, _ stream: Bool) -> Void = { _, _ in }
    private var asked: StreamPriorityMessage?
    private var answering: Task<Void, Never>?
    private var settling: Task<Void, Never>?
    var watching: AnyCancellable?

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
             apply: @escaping (_ preset: StreamSettings) -> Void,
             restore: @escaping (_ user: StreamSettings, _ stream: Bool) -> Void) {
        self.tellMac = tellMac
        self.apply = apply
        self.restore = restore
    }

    func choose(_ next: StreamPriority) {
        guard isTrial, next != choice, canChoose(next) else { return }
        change(to: next)
        if next == .automatic {
            // The last preset can still run while this choice had no answer.
            restore(user, session.inForce)
            session.restored()
            _ = tellMac(StreamPriorityMessage(active: false))
        } else { askMac(for: user) }
    }

    /// The person set a size or rate by hand. That is sent on its own.
    func settingsEdited() {
        guard choice != .automatic else { return }
        change(to: .automatic)
        session.restored()
        _ = tellMac(StreamPriorityMessage(active: false))
    }

    func supportChanged(_ supported: Bool) {
        guard isTrial else { return }
        self.supported = supported
        // The Mac forgets a preset that isn't repeated. After a reconnect the
        // stream also needs it again, because it started with the Mac's settings.
        if supported, choice != .automatic { askMac(for: user) }
    }

    /// For `StreamSession.storesWelcome`.
    func welcome(fps: Int, maxDimension: Int) -> Bool {
        guard isTrial else { return true }
        let isFirst = !session.welcomed
        var reported = user
        reported.fps = UInt32(clamping: fps)
        reported.maxDimension = UInt32(clamping: maxDimension)
        let stores = session.stores(fps: reported.fps, maxDimension: reported.maxDimension)
        // StreamSession stores these once this returns.
        if isFirst, supported, choice != .automatic { askMac(for: reported) }
        return stores
    }

    func connected() {
        guard isTrial else { return }
        session.connected()
        asked = nil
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
              let asked, message == asked, let fps = message.fps, let edge = message.maxDimension else { return }
        self.asked = nil
        answering?.cancel()
        // Exactly what the Mac agreed not to save.
        let preset = StreamSettings(fps: fps, bitrateKbps: user.bitrateKbps, maxDimension: edge)
        guard session.sends(preset) else { return }
        apply(preset)
        requestedEdge = edge
        unsettle()
        settling = Task { [weak self, patience] in
            do { try await Task.sleep(for: patience) } catch { return }
            self?.settled = true
        }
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

    private func askMac(for user: StreamSettings) {
        answering?.cancel()
        answering = Task { [weak self, patience] in
            do { try await Task.sleep(for: patience) } catch { return }
            self?.choose(.automatic)
        }
        // The Mac's settings may have changed while the stream was down. The
        // first Welcome tells, and `welcome` asks then.
        guard session.welcomed else { return }
        let settings = choice.settings(for: user)
        let message = StreamPriorityMessage(active: true, fps: settings.fps, maxDimension: settings.maxDimension)
        asked = message
        if !tellMac(message) { choose(.automatic) }
    }

    private func unsettle() {
        settling?.cancel()
        if settled { settled = false }
    }
}
