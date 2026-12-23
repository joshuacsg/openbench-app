import Foundation
import Network

/// Real handshakes on loopback. No Keychain, no saved pairing, no video port.
@main
@MainActor
private enum RouteProbeTests {
    static func main() async throws {
        try await telling()
        try await silence()
        try await cancelling()
        kinds()
        print("Route probe checks passed")
    }

    static let ours = CompanionKey.generate()!, theirs = CompanionKey.generate()!

    /// Each kind of peer 20 times, with none misread.
    static func telling() async throws {
        var heard = 0
        let mac = try await Peer(key: ours) { link in link.onMessage = { _ in heard += 1 } }
        let busy = try await Peer(key: ours) { link in link.onReady = { link.send(.issue(.busy)) } }
        let another = try await Peer(key: theirs) { _ in }
        let idle = try await Peer(key: ours, hangsUp: true) { _ in }
        let web = try await Peer(key: nil) { $0.send(content: Data("HTTP/1.1 400\r\n\r\n".utf8), completion: .idempotent) }
        let closed = try await Peer(key: ours) { _ in }
        closed.stop()

        for round in 0..<20 {
            for address in ["127.0.0.1", "::1"] {
                func probe(_ peer: Peer) async -> RouteProbe.Outcome { await RouteProbe.run(address, key: ours, port: peer.port) }
                guard case .proved = await probe(mac), case .proved = await probe(busy) else {
                    preconditionFailure("round \(round): the paired Mac did not prove itself at \(address)")
                }
                let wrong = await probe(another), page = await probe(web)
                precondition(wrong == .identityMismatch && page == .identityMismatch, "round \(round): \(wrong), \(page)")
                let off = await probe(idle), nobody = await probe(closed)
                precondition(off == .unreachable && nobody == .unreachable, "round \(round): \(off), \(nobody)")
            }
        }
        precondition(heard == 0, "a probe sent \(heard) messages")
        for peer in [mac, busy, another, idle, web] { peer.stop() }
        print("Passed 20 rounds on IPv4 and IPv6: right key, busy Mac, wrong key, web server, idle Mac, closed port")
    }

    static func silence() async throws {
        let silent = try await Peer(key: nil) { _ in }
        let port = silent.port, start = ContinuousClock.now
        await withTaskGroup(of: RouteProbe.Outcome.self) { group in
            for _ in 0..<20 { group.addTask { await RouteProbe.run("127.0.0.1", key: ours, port: port) } }
            for await outcome in group { precondition(outcome == .unreachable, "silence was read as \(outcome)") }
        }
        let time = start.duration(to: .now)
        precondition(time > .seconds(4) && time < .seconds(6), "\(time)")
        silent.stop()
        print("Passed 20 silent peers: unreachable after \(time)")
    }

    static func cancelling() async throws {
        let silent = try await Peer(key: nil) { _ in }
        let port = silent.port, start = ContinuousClock.now
        let task = Task { await RouteProbe.run("127.0.0.1", key: ours, port: port) }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        let outcome = await task.value
        precondition(outcome == .unreachable && start.duration(to: .now) < .seconds(1), "a cancelled probe kept going")
        silent.stop()
    }

    static func kinds() {
        func kind(_ interface: String, _ local: Bool, _ address: String) -> PairedMac.Route.Kind {
            RouteProbe.kind(interface: interface, isLocalLink: local, address: NWEndpoint.Host(address))
        }
        precondition(kind("utun4", false, "100.90.1.4") == .vpn && kind("ipsec0", false, "10.0.0.2") == .vpn)
        // Neither a Tailscale-like nor a private address proves how it was reached.
        precondition(kind("pdp_ip0", false, "100.90.1.4") == .other && kind("pdp_ip0", false, "10.0.0.2") == .other)
        precondition(kind("en0", true, "100.90.1.4") == .other && kind("en0", true, "8.8.8.8") == .other)
        for address in ["192.168.1.20", "10.1.2.3", "172.16.0.9", "172.31.0.9", "169.254.3.4", "fe80::1", "fd12::5"] {
            precondition(kind("en0", true, address) == .local, address)
        }
        precondition(kind("en0", true, "172.32.0.9") == .other && kind("en0", true, "2001:db8::1") == .other)
    }
}

/// A listener on a free loopback port.
@MainActor
private final class Peer {
    private let listener: NWListener
    private var links: [CompanionLink] = []
    private var raw: [NWConnection] = []
    var port: NWEndpoint.Port { listener.port! }

    convenience init(key: CompanionKey, hangsUp: Bool = false, _ greet: @escaping (CompanionLink) -> Void) async throws {
        try await self.init(parameters: CompanionLink.parameters(key: key)) { peer, connection in
            guard !hangsUp else { connection.cancel(); return }
            let link = CompanionLink(connection)
            peer.links.append(link)
            greet(link)
            link.start()
        }
    }

    /// Speaks TCP only.
    convenience init(key: Never?, _ greet: @escaping (NWConnection) -> Void) async throws {
        try await self.init(parameters: .tcp) { peer, connection in
            peer.raw.append(connection)
            connection.start(queue: .main)
            greet(connection)
        }
    }

    private init(parameters: NWParameters, accept: @escaping @MainActor (Peer, NWConnection) -> Void) async throws {
        listener = try NWListener(using: parameters, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated { if let self { accept(self, connection) } else { connection.cancel() } }
        }
        listener.start(queue: .main)
        for _ in 0..<200 where listener.state != .ready { try await Task.sleep(for: .milliseconds(10)) }
        precondition(listener.state == .ready)
    }

    func stop() {
        listener.cancel()
        for link in links { link.close() }
        for connection in raw { connection.cancel() }
    }
}
