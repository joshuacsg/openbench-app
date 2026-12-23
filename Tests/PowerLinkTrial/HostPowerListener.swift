import Foundation
import Network

/// Accepts a request to lock this Mac while no stream runs, and nothing else.
/// Nothing in the app starts it: it waits for its own consent and for the
/// hardware trial in docs/specs/B06.md.
@MainActor
final class HostPowerListener {
    private let runner: PowerRunner
    private let port: NWEndpoint.Port
    /// Longer than one lock needs. The link's heartbeat would keep it open.
    private let lifetime: Duration
    private var listener: NWListener?
    private var links: [UUID: CompanionLink] = [:]

    init(runner: PowerRunner, port: NWEndpoint.Port = PowerLink.port, lifetime: Duration = .seconds(10)) {
        (self.runner, self.port, self.lifetime) = (runner, port, lifetime)
    }

    var isListening: Bool { listener != nil || !links.isEmpty }
    /// Set once the listener is ready.
    var boundPort: NWEndpoint.Port? { listener?.port.flatMap { $0 == .any ? nil : $0 } }

    func start(key: CompanionKey) throws {
        stop()
        let parameters = CompanionLink.parameters(key: key)
        parameters.allowLocalEndpointReuse = true
        let service = try NWListener(using: parameters, on: port)
        service.newConnectionHandler = { [weak self, weak service] connection in
            MainActor.assumeIsolated {
                guard let self, let service, self.listener === service else { connection.cancel(); return }
                self.accept(connection)
            }
        }
        service.stateUpdateHandler = { [weak self, weak service] state in
            MainActor.assumeIsolated {
                guard let self, let service, self.listener === service, case .failed = state else { return }
                self.stop()
            }
        }
        listener = service
        service.start(queue: .main)
    }

    /// For consent removed, a revoked pairing and a lost device.
    func stop() {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        runner.dropTicket()
        for link in links.values { link.close() }
    }

    private func accept(_ connection: NWConnection) {
        guard links.count < 3 else { connection.cancel(); return }
        let id = UUID(), link = CompanionLink(connection)
        links[id] = link
        link.onMessage = { [weak self, weak link] message in
            guard let self, let link else { return }
            self.receive(message, from: link)
        }
        link.onClose = { [weak self] in self?.links[id] = nil }
        link.start()
        Task { [weak link, lifetime] in
            try? await Task.sleep(for: lifetime)
            link?.close()
        }
    }

    private func receive(_ message: CompanionMessage, from link: CompanionLink) {
        guard case .feature(PowerLink.feature, let payload) = message,
              let request = try? JSONDecoder().decode(PowerWire.Request.self, from: payload) else { link.close(); return }
        let allowed: PowerRunner.Allowed = { [weak self] in self?.listener == nil ? [] : [.lock] }
        let answer: PowerRunner.Answer = { [weak link] reply in
            guard let payload = try? JSONEncoder().encode(reply) else { return }
            link?.send(.feature(name: PowerLink.feature, payload: payload))
        }
        switch request {
        case .ask(let id, .lock): runner.ask(id, .lock, allowed: allowed, answer: answer)
        case .run(let id, let ticket): runner.run(id, ticket, allowed: allowed, answer: answer)
        case .ask, .list: link.close()
        }
    }
}
