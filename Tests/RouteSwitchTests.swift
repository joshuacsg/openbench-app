// Run with Scripts/test-identity-link.sh. One Mac on two loopback addresses,
// each behind a relay that can be cut. The session, both companions, the probe,
// the coordinator and its wiring are the production ones.

extension MemoryKey: Equatable {
    static func routeAddress(_ address: String) -> String? { address }
}

/// Forwards to `target` and counts who tried. nil hangs up on everyone.
@MainActor
private final class Relay {
    private let listener: NWListener
    private let datagrams: Bool
    var target: NWEndpoint?
    /// QUIC handshakes that started here, or accepted TCP connections.
    private(set) var dials = 0
    /// Connection IDs of handshakes seen so far. A connection made earlier can
    /// send its first packet again a second later, also after a cut.
    private var handshakes: Set<Data> = []
    /// Keeps connections open and stops moving bytes, like a lost network.
    var frozen = false
    private var flows: [NWConnection] = []
    var port: NWEndpoint.Port { listener.port! }

    init(host: String, port: NWEndpoint.Port = .any, datagrams: Bool, target: NWEndpoint) async throws {
        self.datagrams = datagrams
        self.target = target
        let parameters: NWParameters = datagrams ? .udp : .tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .init(host), port: port)
        parameters.allowLocalEndpointReuse = true
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated { self?.accept(connection) }
        }
        listener.start(queue: .main)
        for _ in 0..<200 where listener.state != .ready { try await Task.sleep(for: .milliseconds(10)) }
        precondition(listener.state == .ready, "no relay at \(host)")
    }

    private func accept(_ connection: NWConnection) {
        flows.append(connection)
        connection.start(queue: .main)
        guard datagrams else {
            dials += 1
            guard let target else { connection.cancel(); return }
            join(connection, to: target, first: nil)
            return
        }
        connection.receiveMessage { [weak self] data, _, _, _ in
            MainActor.assumeIsolated {
                guard let self, let data else { return }
                // A long header of type Initial. Anything else is left over from before the cut.
                if data.count > 6, data[data.startIndex] & 0xF0 == 0xC0,
                   self.handshakes.insert(Data(data.dropFirst(6).prefix(Int(data[data.startIndex + 5])))).inserted {
                    self.dials += 1
                }
                guard let target = self.target else { connection.cancel(); return }
                self.join(connection, to: target, first: data)
            }
        }
    }

    private func join(_ inner: NWConnection, to target: NWEndpoint, first: Data?) {
        let outer = NWConnection(to: target, using: datagrams ? .udp : .tcp)
        flows.append(outer)
        outer.start(queue: .main)
        if let first { outer.send(content: first, completion: .idempotent) }
        pump(inner, outer)
        pump(outer, inner)
    }

    private func pump(_ from: NWConnection, _ to: NWConnection) {
        let next: @Sendable (Data?, NWConnection.ContentContext?, Bool, NWError?) -> Void = { [weak self] data, _, done, error in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let data, !self.frozen { to.send(content: data, completion: .idempotent) }
                if error != nil || done && !self.datagrams {
                    if !self.frozen { to.cancel() }
                    return
                }
                self.pump(from, to)
            }
        }
        if datagrams { from.receiveMessage(completion: next) }
        else { from.receive(minimumIncompleteLength: 1, maximumLength: 65_536, completion: next) }
    }

    func cut() {
        target = nil
        for flow in flows { flow.cancel() }
        flows = []
    }
}

@MainActor
private final class RoutedViewer {
    let session = StreamSession()
    let companion = ViewerCompanion()
    let routes: ViewerRoutes
    let store: PairedMacs
    private var states: AnyCancellable?
    private var phases: AnyCancellable?

    init(defaults: UserDefaults, port: UInt16) {
        store = PairedMacs(defaults: defaults)
        let store = store
        routes = ViewerRoutes(store: store, actions: .init(
            pairings: ViewerPairings(accounts: { store.addresses.map(MemoryKey.viewerAccount) },
                                     load: { MemoryKey.load(account: $0) },
                                     save: { $0.save(account: $1) },
                                     remove: { MemoryKey.remove(account: $0) }),
            presence: { MemoryKey.presence(account: $0) },
            requireIdentity: { _ in },
            probe: { await RouteProbe.run($0, key: $1.value, port: Loopback.port) }))
        session.persistsStreamSettings = false
        session.isDecodePaused = true
        companion.verifiedHosts = VerifiedHosts(load: { [] }, save: { _ in })
        session.requiresIdentity = { [weak companion] in companion?.requiresIdentity($0) ?? true }
        companion.onIdentity = { [weak session] verdict, fingerprint in session?.identify(verdict, for: fingerprint) }
        routes.connect(to: session, companion: companion, port: port)
        states = session.$state.receive(on: DispatchQueue.main).sink { [weak self] _ in
            guard let self else { return }
            switch self.session.state {
            case .connected:
                self.companion.attach(address: self.session.remoteHostIP, fingerprint: self.session.connectedPeerFingerprint)
            case .disconnected: self.companion.stop()
            default: self.companion.pause()
            }
        }
        phases = session.$identity.receive(on: DispatchQueue.main).sink { [weak self] _ in
            guard let self, self.session.identity.phase == .verified, let address = self.session.remoteHostIP,
                  self.routes.current != address else { return }
            self.routes.verified(at: address)
        }
    }

    func isVerified(at address: String) -> Bool {
        session.state == .connected && session.remoteHostIP == address && session.identity.phase == .verified
            && routes.current == address
    }
}

@main @MainActor
private enum RouteSwitchTests {
    static let host = HostCompanion(displays: VirtualDisplayManager())
    static let first = "127.0.0.1", second = "::1"
    static let input: [ControlMessage] = [.textInput(text: "secret"), .mouseButton(button: 0, pressed: true),
                                          .keyEvent(key: "a", modifiers: 0, pressed: true)]

    static func wait(_ what: String, _ limit: Duration = .seconds(20), until done: () -> Bool) async throws -> Duration {
        let start = ContinuousClock.now
        while !done() {
            guard start.duration(to: .now) < limit else { print("Timed out waiting for", what); exit(1) }
            try await Task.sleep(for: .milliseconds(5))
        }
        return start.duration(to: .now)
    }

    static func main() async throws {
        let video = NWEndpoint.hostPort(host: "127.0.0.1", port: .init(CommandLine.arguments[2])!)
        guard let code = host.pairingCode(address: first), let pair = CompanionKey.parse(code) else { exit(1) }
        _ = MemoryKey(value: pair.key).save(account: MemoryKey.viewerAccount(address: first))
        host.start(certificateURL: URL(fileURLWithPath: CommandLine.arguments[1]))
        _ = try await wait("listener") { host.boundPort != nil }
        let paired = NWEndpoint.hostPort(host: "127.0.0.1", port: host.boundPort!)

        // The same two ports at both addresses, as on a real Mac.
        var pixel = [first: try await Relay(host: first, datagrams: true, target: video)]
        pixel[second] = try await Relay(host: second, port: pixel[first]!.port, datagrams: true, target: video)
        var link = [first: try await Relay(host: first, datagrams: false, target: paired)]
        link[second] = try await Relay(host: second, port: link[first]!.port, datagrams: false, target: paired)
        Loopback.port = link[first]!.port
        func restore(_ address: String) { pixel[address]!.target = video; link[address]!.target = paired }
        func cut(_ address: String) { pixel[address]!.cut(); link[address]!.cut() }

        // Another Mac, with a key of its own, that also answers on the paired port.
        let strangers = try NWListener(using: Loopback.parameters(key: MemoryKey.generate()!), on: .any)
        var met: [CompanionLink] = []
        strangers.newConnectionHandler = { connection in
            MainActor.assumeIsolated { met.append(CompanionLink(connection)); met.last!.start() }
        }
        strangers.start(queue: .main)
        _ = try await wait("the other Mac") { strangers.state == .ready }
        let stranger = NWEndpoint.hostPort(host: "127.0.0.1", port: strangers.port!)

        let suite = "fastport.switch.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let port = pixel[first]!.port.rawValue
        let viewer = RoutedViewer(defaults: defaults, port: port)
        let session = viewer.session, companion = viewer.companion, routes = viewer.routes
        session.connect(host: first, port: port, penPort: port)
        _ = try await wait("the first address") { viewer.isVerified(at: first) && companion.ready }

        // The other address works. Nothing goes there before a tap.
        let before = pixel[second]!.dials + link[second]!.dials
        routes.suggest(second)
        try await Task.sleep(for: .milliseconds(300))
        precondition(before == 0 && pixel[second]!.dials + link[second]!.dials == 0, "reached an address nobody approved")
        await routes.approve(second)
        guard let id = routes.mac?.id, routes.mac?.routes.map(\.address) == [first, second] else { preconditionFailure("not approved") }
        precondition(pixel[second]!.dials == 0 && companion.ready, "approving opened video or cost the paired link")

        // Twenty losses, back and forth. Every time another Mac takes over the
        // old address, and it never sees an attempt at video.
        var times: [Duration] = []
        for round in 0..<20 {
            let old = round.isMultiple(of: 2) ? first : second, new = old == first ? second : first
            companion.setListening(true, quiet: false)
            companion.setMicrophone(true, useAsDefault: false)
            precondition(companion.listening && companion.sharingMicrophone)
            restore(new)
            cut(old)
            link[old]!.target = stranger
            let dialed = pixel[old]!.dials
            // The session gives up a dial that got no answer after 15 s. On a
            // very busy Mac that happened once in about 330 switches.
            let time = try await wait("switch \(round)", .seconds(40)) {
                if session.state != .connected || session.identity.phase != .verified {
                    precondition(!input.contains(where: session.sendViewerInput), "took input during the outage")
                }
                return viewer.isVerified(at: new)
            }
            times.append(time)
            precondition(routes.mac?.id == id && routes.arrived()?.address == new, "another pairing in round \(round)")
            precondition(pixel[old]!.dials == dialed, "dialed another Mac for video in round \(round)")
            _ = try await wait("the paired link \(round)") { companion.ready }
            precondition(!companion.listening && !companion.sharingMicrophone, "media came back by itself")
        }
        precondition(met.count >= 20 && host.connected, "the other Mac was never asked: \(met.count)")

        // Now at the first address. The Mac doesn't notice this loss for a
        // while and says it is busy with this viewer's own dead link.
        restore(second)
        link[first]!.frozen = true
        pixel[first]!.cut()
        let silent = try await wait("a switch while busy") { viewer.isVerified(at: second) }
        let controls = try await wait("the controls after busy", .seconds(25)) { companion.ready }
        link[first]!.frozen = false

        // Nothing works: the ordinary retry stays, with a reason for each address.
        cut(first)
        cut(second)
        _ = try await wait("reasons") { routes.results.count == 2 }
        precondition(routes.results.values.allSatisfy { $0 == .unreachable } && session.retryAttempt > 0)
        restore(second)
        _ = try await wait("the ordinary retry", .seconds(40)) { viewer.isVerified(at: second) }

        // Turned off, a loss stays a loss.
        routes.setAutomatic(false)
        restore(first)
        let quiet = pixel[first]!.dials + link[first]!.dials
        cut(second)
        _ = try await wait("the loss") { session.retryAttempt >= 2 }
        precondition(pixel[first]!.dials + link[first]!.dials == quiet, "switched although it is off")
        session.disconnect()
        try await Task.sleep(for: .milliseconds(200))
        precondition(session.state == .disconnected && companion.state == .unpaired)

        // A new viewer finds the approvals again.
        precondition(PairedMacs(defaults: defaults).mac(id)?.routes.count == 2)
        times.sort()
        print("Route switches passed: 20 of 20, median \(times[10]), slowest \(times.last!), busy \(silent), controls \(controls) later")
        print("(loss is noticed after 2.5 s here and 8 s in the app)")
        strangers.cancel()
        host.stop()
    }
}
