import Foundation
import Network

/// How the video connection reached the Mac. Built from the connection's own
/// path, so an address alone never turns a route into a VPN.
struct ConnectionRoute: Codable, Hashable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable {
        case loopback, localNetwork, vpn, cellular, unknown
    }

    /// The radio below a VPN, or the interface itself without one.
    enum Underlay: String, Codable, CaseIterable, Sendable {
        case wifi, cellular, unknown
    }

    struct Interface: Equatable, Sendable {
        let name: String
        let type: NWInterface.InterfaceType
    }

    var kind: Kind
    var underlay: Underlay
    var address: String?

    init(kind: Kind, underlay: Underlay = .unknown, address: String? = nil) {
        (self.kind, self.underlay, self.address) = (kind, underlay, address)
    }

    /// `interfaces` are in the system's preference order. Only the first one
    /// carries this connection.
    init(interfaces: [Interface], address: String?) {
        self.address = address
        let radio = interfaces.lazy.compactMap { Self.underlay($0.type) }.first ?? .unknown
        guard let first = interfaces.first else {
            (kind, underlay) = (.unknown, .unknown)
            return
        }
        underlay = radio
        if first.type == .loopback || first.name.hasPrefix("lo") || address.map(Self.isLoopback) == true {
            (kind, underlay) = (.loopback, .unknown)
        } else if ["utun", "ipsec", "ppp"].contains(where: first.name.hasPrefix) {
            kind = .vpn
        } else if first.type == .cellular {
            kind = .cellular
        } else if first.type == .wifi || first.type == .wiredEthernet, address.map(Self.isPrivate) == true {
            kind = .localNetwork
        } else {
            kind = .unknown
        }
    }

    init(path: NWPath) {
        var address: String?
        if case .hostPort(let host, _)? = path.remoteEndpoint { address = "\(host)" }
        self.init(interfaces: path.availableInterfaces.map { Interface(name: $0.name, type: $0.type) },
                  address: address)
    }

    /// A tunnel rarely lists the radio below it. Fill that in from the device
    /// and leave every other route as the connection reported it.
    func over(_ device: Underlay) -> Self {
        guard kind == .vpn, underlay == .unknown else { return self }
        return Self(kind: kind, underlay: device, address: address)
    }

    private static func underlay(_ type: NWInterface.InterfaceType) -> Underlay? {
        switch type {
        case .wifi: .wifi
        case .cellular: .cellular
        default: nil
        }
    }

    private static func isLoopback(_ address: String) -> Bool {
        let bare = address.split(separator: "%").first.map(String.init) ?? address
        return IPv4Address(bare)?.isLoopback == true || IPv6Address(bare)?.isLoopback == true
    }

    /// Private, link-local and unique local ranges. 100.64.0.0/10 is left out:
    /// carriers and VPNs both use it.
    static func isPrivate(_ address: String) -> Bool {
        let bare = address.split(separator: "%").first.map(String.init) ?? address
        if let bytes = IPv4Address(bare)?.rawValue.map({ $0 }) {
            return bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1])) ||
                (bytes[0] == 192 && bytes[1] == 168) || (bytes[0] == 169 && bytes[1] == 254)
        }
        guard let bytes = IPv6Address(bare)?.rawValue.map({ $0 }) else { return false }
        return bytes[0] & 0xFE == 0xFC || (bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80)
    }
}

/// The last thing a connection said about itself. `StreamSession` feeds it the
/// raw state, which still has the route and the typed error.
@MainActor
final class ConnectionFacts: ObservableObject {
    /// The session's own reasons for a failure. The card shows them, and the
    /// support report recognizes them in any language.
    nonisolated static let timedOut = String(localized: "Connection timed out")
    nonisolated static let noTrafficAfterResume = String(localized: "No traffic after resume")
    nonisolated static let stoppedResponding = String(localized: "Stream stopped responding")
    nonisolated static let cancelled = String(localized: "Connection cancelled")
    nonisolated static let ended = String(localized: "Stream ended")
    nonisolated static let trustPending = String(localized: "Trust decision still pending")
    nonisolated static let wrongMac = String(localized: "This isn’t your paired Mac.")
    nonisolated static let unprovenMac = String(localized: "This Mac couldn’t prove it’s the one you paired.")
    nonisolated static let pairingRequired = String(localized: "This Mac only accepts paired viewers. Pair this device in FastPort Host, then connect again.")

    @Published private(set) var route: ConnectionRoute?
    private(set) var error: NWError?

    func observe(_ state: NWConnection.State, on connection: NWConnection) {
        switch state {
        case .preparing: // A new dial. Forget the previous one.
            error = nil
            if route != nil { route = nil }
        case .ready:
            error = nil
            publish(connection.currentPath)
            connection.pathUpdateHandler = { [weak self, weak connection] path in
                DispatchQueue.main.async {
                    guard let self, let connection, connection.state == .ready else { return }
                    self.publish(path)
                }
            }
        case .failed(let error), .waiting(let error):
            // A dial that never became ready still has a route worth reporting.
            if route == nil, let path = connection.currentPath { publish(path) }
            self.error = error
        default: break
        }
    }

    private func publish(_ path: NWPath?) {
        var next = path.map(ConnectionRoute.init(path:)) ?? ConnectionRoute(kind: .unknown)
        // A later update may leave the endpoint out. The connection still has it.
        if next.address == nil { next.address = route?.address }
        if route != next { route = next }
    }
}

/// Which radio this device would use below a tunnel. A full-tunnel VPN hides it
/// from the connection's own path.
@MainActor
final class DeviceUnderlay: ObservableObject {
    @Published private(set) var current: ConnectionRoute.Underlay = .unknown
    private var satisfied: [ConnectionRoute.Underlay: Bool] = [:]
    private var monitors: [NWPathMonitor] = []

    func start() {
        guard monitors.isEmpty else { return }
        for (type, value) in [(NWInterface.InterfaceType.wifi, ConnectionRoute.Underlay.wifi), (.cellular, .cellular)] {
            let monitor = NWPathMonitor(requiredInterfaceType: type)
            monitor.pathUpdateHandler = { [weak self] path in
                let up = path.status == .satisfied
                DispatchQueue.main.async { self?.set(value, up) }
            }
            monitor.start(queue: .main)
            monitors.append(monitor)
        }
    }

    func stop() {
        for monitor in monitors { monitor.cancel() }
        monitors = []
        satisfied = [:]
    }

    private func set(_ value: ConnectionRoute.Underlay, _ up: Bool) {
        satisfied[value] = up
        let next = Self.preferred(wifi: satisfied[.wifi], cellular: satisfied[.cellular])
        if next != current { current = next }
    }

    /// The system prefers Wi-Fi when both are up. Say unknown until Wi-Fi has
    /// answered, so an early cellular reply can't label the wrong row.
    nonisolated static func preferred(wifi: Bool?, cellular: Bool?) -> ConnectionRoute.Underlay {
        switch (wifi, cellular) {
        case (true, _): .wifi
        case (false, true): .cellular
        default: .unknown
        }
    }
}
