import Foundation
import Network

/// The lock link on loopback, with a Mac that only counts.
@main @MainActor
struct PowerLinkTests {
    private static let local: NWEndpoint.Host = "127.0.0.1"
    private static let system = FakePowerSystem()
    private static var clock = ContinuousClock.now
    private static var opened = 0
    private static var candidates: [CompanionLink] = []
    private static let powerKey = CompanionKey.generate()!
    private static let pairingKey = CompanionKey.generate()!

    private static func wait(_ message: String, _ limit: Duration = .seconds(5), until done: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: limit)
        while !done() {
            precondition(ContinuousClock.now < deadline, "timeout awaiting \(message)")
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// A hand-written peer that sends exactly what a test tells it to.
    @MainActor private final class Peer {
        let link: CompanionLink
        var replies: [PowerWire.Reply] = []
        var others = 0
        var closed = false

        init(_ port: NWEndpoint.Port, key: CompanionKey = powerKey) {
            link = CompanionLink(NWConnection(host: local, port: port, using: CompanionLink.parameters(key: key)))
            link.onClose = { [weak self] in self?.closed = true }
            link.onMessage = { [weak self] message in
                guard case .feature(PowerLink.feature, let payload) = message,
                      let reply = try? JSONDecoder().decode(PowerWire.Reply.self, from: payload)
                else { self?.others += 1; return }
                self?.replies.append(reply)
            }
            link.start()
        }

        func send(_ request: PowerWire.Request) {
            link.send(.feature(name: PowerLink.feature, payload: try! JSONEncoder().encode(request)))
        }

        func ticket(_ id: UUID) async -> UUID {
            let count = replies.count
            send(.ask(id: id, action: .lock))
            await wait("ticket") { replies.count > count }
            guard case .ticket(id, let ticket)? = replies.last else { preconditionFailure("\(replies)") }
            return ticket
        }

        func state(_ request: PowerWire.Request) async -> PowerWire.State {
            let count = replies.count
            send(request)
            await wait("state") { replies.count > count }
            guard case .state(_, let state) = replies[count] else { preconditionFailure("\(replies)") }
            return state
        }
    }

    static func main() async throws {
        var limits = PowerRunner.Limits()
        limits.lockConfirmation = .milliseconds(200)
        limits.look = .milliseconds(10)
        let runner = PowerRunner(system: system, limits: limits) { clock }
        let listener = HostPowerListener(runner: runner, port: .any, lifetime: .seconds(2))
        precondition(!listener.isListening, "listening before it was started")
        try listener.start(key: powerKey)
        await wait("listener") { listener.boundPort != nil }
        let port = listener.boundPort!

        // The two keys don't open each other's link.
        let refused = await PowerLinkRequest.lock(host: local, port: port, key: pairingKey, patience: .seconds(2))
        precondition(refused == .notSent && system.calls == 0, "the pairing key opened the lock link")
        let companion = try NWListener(using: CompanionLink.parameters(key: pairingKey), on: .any)
        companion.newConnectionHandler = { connection in
            MainActor.assumeIsolated {
                let link = CompanionLink(connection)
                link.onReady = { opened += 1 }
                candidates.append(link)
                link.start()
            }
        }
        companion.start(queue: .main)
        await wait("pairing listener") { companion.port.map { $0 != .any } ?? false }
        let wrong = Peer(companion.port!)
        await wait("wrong key to close") { wrong.closed }
        let right = Peer(companion.port!, key: pairingKey)
        await wait("the pairing key itself") { opened == 1 && right.link.ready }
        precondition(!wrong.link.ready, "the lock key opened the paired link")
        right.link.close()
        for link in candidates { link.close() }
        companion.cancel()

        // Anything but a lock closes the link, and nothing else is ever said.
        let id = UUID()
        let others: [CompanionMessage] = [
            .attach(fingerprint: String(repeating: "a", count: 64)), .listCommands, .moveWindow(displayID: nil),
            .listen(enabled: true, quiet: false), .clipboard(id: id, text: "text"), .pcm(Data([1, 2])),
            .feature(name: CompanionMessage.featureHello, payload: Data()),
            .feature(name: PowerWire.feature, payload: try JSONEncoder().encode(PowerWire.Request.ask(id: id, action: .lock))),
            .feature(name: PowerLink.feature, payload: Data("junk".utf8)),
            .feature(name: PowerLink.feature, payload: try JSONEncoder().encode(PowerWire.Request.ask(id: id, action: .sleep))),
            .feature(name: PowerLink.feature, payload: try JSONEncoder().encode(PowerWire.Request.list))
        ]
        for message in others {
            let peer = Peer(port)
            await wait("link") { peer.link.ready }
            peer.link.send(message)
            await wait("\(message) to close the link", .seconds(1)) { peer.closed }
            precondition(peer.replies.isEmpty && peer.others == 0, "answered \(message)")
        }
        precondition(system.calls == 0)

        // Stale, invented and repeated tickets.
        let peer = Peer(port)
        await wait("link") { peer.link.ready }
        var ticket = await peer.ticket(id)
        clock += .seconds(5)
        var state = await peer.state(.run(id: id, ticket: ticket))
        precondition(state == .expired)
        state = await peer.state(.run(id: id, ticket: UUID()))
        precondition(state == .expired && system.calls == 0)
        ticket = await peer.ticket(id)
        state = await peer.state(.run(id: id, ticket: ticket))
        precondition(state == .requested && system.locks == 1)
        await wait("confirmation") { peer.replies.last == .state(id: id, state: .confirmed) }
        state = await peer.state(.run(id: id, ticket: ticket))
        precondition(state == .expired && system.locks == 1, "replayed")
        precondition(peer.others == 0)
        await wait("an idle link to end", .seconds(3)) { peer.closed }

        // The phone's side: one attempt, and only "locked" when macOS says so.
        var result = await PowerLinkRequest.lock(host: local, port: port, key: powerKey)
        precondition(result == .notSent && system.locks == 1, "ignored the pace")
        clock += .seconds(10)
        system.isLocked = false
        result = await PowerLinkRequest.lock(host: local, port: port, key: powerKey)
        precondition(result == .locked && system.locks == 2)
        clock += .seconds(10)
        (system.isLocked, system.obeys) = (false, false)
        result = await PowerLinkRequest.lock(host: local, port: port, key: powerKey)
        precondition(result == .unconfirmed && system.locks == 3)
        clock += .seconds(10)
        system.canLock = false
        result = await PowerLinkRequest.lock(host: local, port: port, key: powerKey)
        precondition(result == .notSent && system.locks == 3, "locked without Accessibility")
        system.canLock = true

        // Stopped between the ticket and the request: closed at once.
        let last = Peer(port)
        await wait("link") { last.link.ready }
        ticket = await last.ticket(id)
        let began = ContinuousClock.now
        listener.stop()
        last.send(.run(id: id, ticket: ticket))
        await wait("the open link to close", .seconds(1)) { last.closed }
        precondition(!listener.isListening && system.locks == 3)
        result = await PowerLinkRequest.lock(host: local, port: port, key: powerKey, patience: .milliseconds(800))
        precondition(result == .notSent && system.locks == 3 && began.duration(to: .now) < .seconds(1), "still answers")
        print("Lock link passed (keys kept apart, \(others.count) other messages refused, tickets, results, stop)")
    }
}
