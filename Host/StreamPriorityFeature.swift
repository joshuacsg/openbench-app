import Foundation

/// A viewer's preset lasts for its session, but the engine reports it like any
/// other settings change, and `HostManager` saves those as the Mac's own. The
/// viewer announces a preset here first and applies it after the answer.
@MainActor
final class StreamPriorityFeature: HostFeature {
    static let name = StreamPriorityMessage.feature
    /// It only keeps this Mac's own settings from changing.
    static let worksInViewOnly = true
    private struct Preset: Equatable { let fps, maxDimension: UInt32 }

    private var presets: [Preset] = []
    private var reply: HostFeatureReply?
    private var forgetting: Task<Void, Never>?
    /// The last report of a preset can trail its end.
    private let grace: Duration

    init(grace: Duration = .seconds(5)) { self.grace = grace }

    /// Whether the engine's report describes a preset, not the Mac's settings.
    func covers(fps: UInt32?, maxDimension: UInt32?) -> Bool {
        presets.contains { $0.fps == fps && $0.maxDimension == maxDimension }
    }

    func attached(_ reply: HostFeatureReply) {
        self.reply = reply
        // A returning viewer repeats its preset. Another viewer has none.
        forgetSoon()
    }

    func receive(_ payload: Data) {
        guard let message = try? JSONDecoder().decode(StreamPriorityMessage.self, from: payload) else { return }
        guard message.active else { forgetSoon(); return }
        guard let fps = message.fps, let edge = message.maxDimension,
              (1...120).contains(fps), edge <= 8192 else { return }
        forgetting?.cancel()
        let preset = Preset(fps: fps, maxDimension: edge)
        presets.removeAll { $0 == preset }
        presets = presets.suffix(7) + [preset]
        reply?.send(message)
    }

    /// The stream can outlive the link and still report the preset, so nothing
    /// is forgotten here.
    func detached() {
        reply = nil
        forgetting?.cancel()
    }

    private func forgetSoon() {
        forgetting?.cancel()
        guard !presets.isEmpty else { return }
        forgetting = Task { [weak self, grace] in
            do { try await Task.sleep(for: grace) } catch { return }
            self?.presets = []
        }
    }
}
