import Foundation
import Network

/// Asks whether the device at an address holds a pairing key. A finished
/// handshake is the proof, even when the Mac then says that it is busy.
/// Nothing is sent, and the video port is never touched.
@MainActor
enum RouteProbe {
    enum Outcome: Equatable, Sendable {
        case proved(PairedMac.Route.Kind)
        case unreachable
        case identityMismatch
    }

    static func run(_ address: String, key: CompanionKey, port: NWEndpoint.Port? = nil,
                    timeout: Duration = .seconds(5)) async -> Outcome {
        let connection = NWConnection(host: .init(address), port: port ?? CompanionLink.port, using: CompanionLink.parameters(key: key))
        let link = CompanionLink(connection)
        let deadline = Task {
            try? await Task.sleep(for: timeout)
            link.close()
        }
        defer { deadline.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                var waiting: CheckedContinuation<Outcome, Never>? = continuation
                func finish(_ outcome: Outcome) {
                    waiting?.resume(returning: outcome)
                    waiting = nil
                }
                link.onReady = {
                    finish(.proved(kind(of: connection)))
                    link.close()
                }
                link.onClose = { finish(outcome(of: link.failure)) }
                if Task.isCancelled { link.close() } else { link.start() }
            }
        } onCancel: {
            Task { @MainActor in link.close() }
        }
    }

    /// Only a handshake that was refused says anything about identity. A Mac
    /// that is not streaming hangs up before one.
    static func outcome(of failure: NWError?) -> Outcome {
        guard case .tls(let status)? = failure else { return .unreachable }
        switch status {
        case errSSLClosedGraceful, errSSLClosedAbort, errSSLClosedNoNotify, errSSLNetworkTimeout: return .unreachable
        default: return .identityMismatch
        }
    }

    private static func kind(of connection: NWConnection) -> PairedMac.Route.Kind {
        guard let interface = connection.currentPath?.availableInterfaces.first else { return .other }
        var address: NWEndpoint.Host?
        if case .hostPort(let host, _)? = connection.currentPath?.remoteEndpoint { address = host }
        return kind(interface: interface.name, isLocalLink: [.wifi, .wiredEthernet].contains(interface.type),
                    address: address)
    }

    static func kind(interface: String, isLocalLink: Bool, address: NWEndpoint.Host?) -> PairedMac.Route.Kind {
        if ["utun", "ipsec", "ppp"].contains(where: interface.hasPrefix) { return .vpn }
        guard isLocalLink else { return .other }
        switch address {
        case .ipv4(let ip)?:
            let bytes = [UInt8](ip.rawValue)
            let isPrivate = bytes[0] == 10 || bytes[0] == 172 && (16...31).contains(bytes[1])
                || bytes[0] == 192 && bytes[1] == 168
            return isPrivate || ip.isLinkLocal ? .local : .other
        case .ipv6(let ip)?:
            return ip.isLinkLocal || ip.isUniqueLocal ? .local : .other
        default: return .other
        }
    }
}
