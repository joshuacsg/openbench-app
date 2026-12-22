import Foundation

/// Tells the viewer which display holds the focused window, as a display
/// number and nothing else. Looks only while the viewer asks for it.
@MainActor
final class FocusDisplayFeature: HostFeature {
    static let name = "focus-display"
    static let worksInViewOnly = true
    private struct Request: Decodable { let enabled: Bool }
    private struct Report: Encodable { let display: UInt32? }

    private let read: @MainActor () -> UInt32?
    private let interval: Duration
    private var reply: HostFeatureReply?
    private var polling: Task<Void, Never>?

    init(every interval: Duration = .milliseconds(600), read: @escaping @MainActor () -> UInt32?) {
        self.interval = interval
        self.read = read
    }

    func attached(_ reply: HostFeatureReply) { self.reply = reply }

    func receive(_ payload: Data) {
        guard let request = try? JSONDecoder().decode(Request.self, from: payload) else { return }
        if !request.enabled { stop() } else if polling == nil { poll() }
    }

    func detached() {
        stop()
        reply = nil
    }

    private func stop() {
        polling?.cancel()
        polling = nil
    }

    private func poll() {
        polling = Task { [weak self, interval] in
            var last: UInt32?
            var sent: UInt32?
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                guard let self, let reply = self.reply else { return }
                // Two equal readings, so a window passing by is not reported.
                let now = self.read()
                if now == last, now != sent, reply.send(Report(display: now)) { sent = now }
                last = now
            }
        }
    }
}
