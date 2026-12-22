import Darwin
import Foundation

/// What the procedure needs from the running host. It goes behind a protocol
/// because every step ends something real.
@MainActor
protocol LostDeviceSystem: AnyObject {
    func holdSharing()
    func closeCompanion()
    func revokePairings()
    func stopEngine()
    var engineGone: Bool { get }
    var companionClosed: Bool { get }
    var streamPortsFree: Bool { get }
    var pairingKey: KeyPresence { get }
}

struct LostDeviceResult: Equatable {
    var engineGone = false
    var portsFree = false
    var linkClosed = false
    var key = KeyPresence.unavailable

    var streamOff: Bool { engineGone && portsFree }
    var keyDeleted: Bool { key == .absent }
    var finished: Bool { streamOff && linkClosed && keyDeleted }
}

/// Ends all sharing without asking the lost device to cooperate, then reads
/// back what is really true.
@MainActor
final class LostDevice: ObservableObject {
    enum Phase: Equatable { case idle, working, done(LostDeviceResult) }
    nonisolated static let patience: Duration = .seconds(5)

    @Published private(set) var phase = Phase.idle
    private unowned let system: any LostDeviceSystem
    init(system: any LostDeviceSystem) { self.system = system }

    func run(patience: Duration = patience) async {
        guard phase != .working else { return }
        phase = .working
        // Closing the listener first means a viewer that retries now finds
        // nothing, even while the engine takes its time to exit.
        system.holdSharing()
        system.closeCompanion()
        system.revokePairings()
        system.stopEngine()

        let deadline = ContinuousClock.now.advanced(by: patience)
        var result = verify()
        while !(result.streamOff && result.linkClosed), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
            result = verify()
        }
        phase = .done(result)
    }

    func dismiss() {
        if phase != .working { phase = .idle }
    }

    private func verify() -> LostDeviceResult {
        let gone = system.engineGone
        // Only probe the ports once our engine can't be the one holding them.
        return LostDeviceResult(engineGone: gone, portsFree: gone && system.streamPortsFree,
                                linkClosed: system.companionClosed, key: system.pairingKey)
    }
}

/// Reads the ports the way a viewer meets them.
enum PortProbe {
    private static func address(_ port: UInt16, _ host: in_addr_t) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = host.bigEndian
        return address
    }

    private static func call(_ kind: Int32, _ address: sockaddr_in,
                             _ body: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32? {
        let descriptor = socket(AF_INET, kind, 0)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var address = address
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return status == 0 ? 0 : errno
    }

    /// Binds and releases it again. Nothing is received.
    static func udpFree(_ port: UInt16) -> Bool { call(SOCK_DGRAM, address(port, INADDR_ANY), bind) == 0 }

    static func tcpRefused(_ port: UInt16) -> Bool {
        call(SOCK_STREAM, address(port, INADDR_LOOPBACK), connect) == ECONNREFUSED
    }
}
