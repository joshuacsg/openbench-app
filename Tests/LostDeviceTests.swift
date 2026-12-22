import Darwin
import Foundation
import Network

@MainActor
private final class FakeSystem: LostDeviceSystem {
    var order: [String] = []
    var engineGone = true
    var companionClosed = true
    var streamPortsFree = true
    var pairingKey = KeyPresence.absent
    var portProbes = 0
    func holdSharing() { order.append("hold") }
    func closeCompanion() { order.append("link") }
    func revokePairings() { order.append("key") }
    func stopEngine() { order.append("engine") }
}

@main @MainActor
struct LostDeviceTests {
    private static func run(_ change: (FakeSystem) -> Void) async -> (LostDeviceResult, FakeSystem, LostDevice) {
        let system = FakeSystem()
        change(system)
        let sut = LostDevice(system: system)
        await sut.run(patience: .milliseconds(250))
        guard case .done(let result) = sut.phase else { fatalError("no result") }
        return (result, system, sut)
    }

    /// A socket of our own on a free port, so no real one is touched.
    private static func holding(_ kind: Int32, _ body: (UInt16) -> Void) {
        let descriptor = socket(AF_INET, kind, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                precondition(bind(descriptor, $0, size) == 0 && getsockname(descriptor, $0, &size) == 0)
            }
        }
        if kind == SOCK_STREAM { precondition(listen(descriptor, 1) == 0) }
        let port = UInt16(bigEndian: address.sin_port)
        body(port)
        close(descriptor)
        precondition(kind == SOCK_STREAM ? PortProbe.tcpRefused(port) : PortProbe.udpFree(port), "still held after closing")
    }

    static func main() async {
        let (good, system, sut) = await run { _ in }
        precondition(good.finished && good.streamOff && good.linkClosed && good.keyDeleted)
        precondition(system.order == ["hold", "link", "key", "engine"])
        sut.dismiss()
        precondition(sut.phase == .idle)

        // Each check failing alone is named, and nothing claims success.
        typealias Case = (name: String, change: (FakeSystem) -> Void, stream: Bool, link: Bool, key: Bool)
        let cases: [Case] = [
            ("engine", { $0.engineGone = false }, false, true, true),
            ("ports", { $0.streamPortsFree = false }, false, true, true),
            ("link", { $0.companionClosed = false }, true, false, true),
            ("key present", { $0.pairingKey = .present }, true, true, false),
            ("Keychain locked", { $0.pairingKey = .unavailable }, true, true, false)
        ]
        for item in cases {
            let (result, _, _) = await run(item.change)
            precondition(!result.finished && result.streamOff == item.stream && result.linkClosed == item.link
                         && result.keyDeleted == item.key, item.name)
        }

        // Pressing twice runs once. Try again runs it all again.
        let twice = FakeSystem()
        twice.engineGone = false
        let procedure = LostDevice(system: twice)
        async let first: Void = procedure.run(patience: .milliseconds(300))
        async let second: Void = procedure.run(patience: .milliseconds(300))
        try? await Task.sleep(for: .milliseconds(100))
        precondition(procedure.phase == .working && twice.order.count == 4)
        procedure.dismiss()
        precondition(procedure.phase == .working, "closing the panel hid a running procedure")
        // The engine exits while we wait, so the result is a success.
        twice.engineGone = true
        _ = await (first, second)
        precondition(twice.order.count == 4)
        guard case .done(let result) = procedure.phase, result.finished else { fatalError("late exit missed") }
        await procedure.run(patience: .milliseconds(100))
        precondition(twice.order.count == 8)

        holding(SOCK_DGRAM) { precondition(!PortProbe.udpFree($0)) }
        holding(SOCK_STREAM) { precondition(!PortProbe.tcpRefused($0)) }
        print("Lost device passed (\(cases.count) single failures, order, one run at a time, port checks)")
    }
}
