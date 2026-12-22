
// Run with Scripts/test-identity-link.sh. Appended to the companions and the
// fakes of CompanionSessionTests.

/// Wires a session to its companion the way StreamView does.
@MainActor
private final class Viewer {
    let session = StreamSession()
    let companion = ViewerCompanion()
    private var states: AnyCancellable?

    init() {
        session.persistsStreamSettings = false
        session.isDecodePaused = true
        companion.verifiedHosts = VerifiedHosts(load: { [] }, save: { _ in })
        session.requiresIdentity = { [weak companion] in companion?.requiresIdentity($0) ?? true }
        companion.onIdentity = { [weak session] verdict, fingerprint in session?.identify(verdict, for: fingerprint) }
        states = session.$state.receive(on: DispatchQueue.main).sink { [weak self] _ in
            guard let self else { return }
            switch self.session.state {
            case .connected: self.companion.attach(address: Loopback.address, fingerprint: self.session.connectedPeerFingerprint)
            case .disconnected: self.companion.stop()
            default: self.companion.pause()
            }
        }
    }

    var takesInput: Bool { session.state == .connected && session.identity.allowsInput }
    func connect(_ port: UInt16) { session.connect(host: Loopback.address, port: port, penPort: port) }
}

@main @MainActor
private enum IdentityLinkTests {
    static let host = HostCompanion(displays: VirtualDisplayManager())
    static let certificate = URL(fileURLWithPath: CommandLine.arguments[1])
    static let ours = UInt16(CommandLine.arguments[2])!
    static let other = UInt16(CommandLine.arguments[3])!

    static func wait(_ what: String, _ limit: Duration = .seconds(6), until done: () -> Bool) async throws -> Duration {
        let start = ContinuousClock.now
        while !done() {
            guard start.duration(to: .now) < limit else { print("Timed out waiting for", what); exit(1) }
            try await Task.sleep(for: .milliseconds(5))
        }
        return start.duration(to: .now)
    }

    /// From dial to verdict, checking all the way that nothing opened early.
    static func verdict(_ viewer: Viewer, _ port: UInt16, _ limit: Duration = .seconds(6),
                        until done: (HostIdentity.Phase) -> Bool) async throws -> Duration {
        viewer.connect(port)
        return try await wait("a verdict", limit) {
            let phase = viewer.session.identity.phase
            if viewer.session.state == .connected { precondition(phase != .unpaired, "treated as unpaired") }
            precondition(viewer.takesInput == (viewer.session.state == .connected && phase == .verified))
            return done(phase)
        }
    }

    static func startHost() async throws {
        host.start(certificateURL: certificate)
        _ = try await wait("listener") { host.boundPort != nil }
        Loopback.port = host.boundPort
    }

    static func main() async throws {
        guard let code = host.pairingCode(address: Loopback.address), let pair = CompanionKey.parse(code) else { exit(1) }
        _ = MemoryKey(value: pair.key).save(account: MemoryKey.viewerAccount(address: Loopback.address))
        try await startHost()
        let first = Viewer(), second = Viewer()

        let match = try await verdict(first, ours) { $0 == .verified }
        precondition(match < .seconds(2), "verified in \(match)")
        // The other device finds the link taken and is verified all the same.
        let busy = try await verdict(second, ours) { $0 == .verified }
        precondition(busy < .seconds(2) && second.companion.state == .busy && first.companion.ready, "busy \(busy)")
        second.session.disconnect()

        // Same address, but another process answers on the video port.
        first.session.disconnect()
        let foreign = try await verdict(first, other, .seconds(12)) { $0 == .mismatch }
        guard case .failed = first.session.state else { preconditionFailure("stayed connected") }
        try await Task.sleep(for: .seconds(2))
        precondition(first.session.retryDate == nil && first.session.remoteHostIP == nil && !first.takesInput)

        // The paired link is gone. The video connection alone proves nothing.
        host.stop()
        let blocked = try await verdict(first, ours, .seconds(10)) { $0 == .unreachable(.link) }
        precondition(!first.takesInput && !first.session.identity.showsPicture)
        try await startHost()
        first.companion.verifyAgain()
        _ = try await wait("recovery") { first.session.identity.phase == .verified }
        precondition(first.takesInput)
        first.session.disconnect()
        print("Identity path passed: verified \(match), while busy \(busy), another Mac \(foreign), no link \(blocked)")
        host.stop()
    }
}
