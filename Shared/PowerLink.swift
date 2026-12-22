import Foundation
import Network

/// A second, much narrower link for locking a Mac without a stream. Its key is
/// not the pairing key, and it can lock and nothing else. See docs/specs/B06.md.
enum PowerLink {
    static let port: NWEndpoint.Port = 9004
    /// The same requests as the paired link, under a name that link never uses.
    static let feature = "power-lock"
}

/// One lock over a link of its own, for the phone side of the trial. It never
/// tries twice.
@MainActor
final class PowerLinkRequest {
    enum Result: Equatable {
        case locked
        /// The Mac was told to lock, or may have been. Nothing confirmed it.
        case unconfirmed
        /// Certain: the Mac was not told to lock.
        case notSent
    }

    private let link: CompanionLink
    private let id = UUID()
    private var ran = false
    private var done: CheckedContinuation<Result, Never>?

    private init(_ link: CompanionLink) { self.link = link }

    static func lock(host: NWEndpoint.Host, port: NWEndpoint.Port = PowerLink.port, key: CompanionKey,
                     patience: Duration = .seconds(5)) async -> Result {
        let request = PowerLinkRequest(CompanionLink(
            NWConnection(host: host, port: port, using: CompanionLink.parameters(key: key))))
        return await request.run(patience)
    }

    private func run(_ patience: Duration) async -> Result {
        let timer = Task { [weak self] in
            do { try await Task.sleep(for: patience) } catch { return }
            self?.end(nil)
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { result in
            done = result
            link.onReady = { [weak self] in
                guard let self else { return }
                self.send(.ask(id: self.id, action: .lock))
            }
            link.onMessage = { [weak self] in self?.receive($0) }
            link.onClose = { [weak self] in self?.end(nil) }
            link.start()
        }
    }

    private func receive(_ message: CompanionMessage) {
        guard case .feature(PowerLink.feature, let payload) = message,
              let reply = try? JSONDecoder().decode(PowerWire.Reply.self, from: payload) else { end(nil); return }
        switch reply {
        case .ticket(id, let ticket) where !ran:
            ran = true
            send(.run(id: id, ticket: ticket))
        case .state(id, .requested): break
        case .state(id, .confirmed): end(.locked)
        case .state(id, .failed): end(.unconfirmed)
        case .state(id, _): end(.notSent)
        default: end(nil)
        }
    }

    private func send(_ request: PowerWire.Request) {
        guard let payload = try? JSONEncoder().encode(request) else { return }
        link.send(.feature(name: PowerLink.feature, payload: payload))
    }

    /// Without an answer, only a request that was never sent is certain.
    private func end(_ result: Result?) {
        guard let done else { return }
        self.done = nil
        link.close()
        done.resume(returning: result ?? (ran ? .unconfirmed : .notSent))
    }
}
