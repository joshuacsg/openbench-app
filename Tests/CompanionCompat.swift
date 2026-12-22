// Appended by Scripts/test-companion-compat.sh to one version's session files
// and its in-memory fakes. Runs as a Mac or as a viewer in its own process, so
// two different versions meet over a real TLS loopback link.
private extension HostCompanion {
    var boundPort: UInt16? {
        guard let port = listener?.port, port != .any else { return nil }
        return port.rawValue
    }
}

private extension ViewerCompanion {
    var channel: CompanionLink? { link }
}

private struct Failure: Error, CustomStringConvertible { let description: String }

#if FEATURES
/// Pushes at the first moment it may, and keeps pushing.
private final class Pushy: HostFeature {
    static let name = "pushy.v1"
    var attaches = 0
    var pushes = 0
    var received = 0
    private var task: Task<Void, Never>?
    func attached(_ reply: HostFeatureReply) {
        attaches += 1
        task = Task { [weak self] in
            while !Task.isCancelled {
                if reply.send(["push": true]) { self?.pushes += 1 }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }
    func receive(_ payload: Data) { received += 1 }
    func detached() { task?.cancel(); task = nil }
}
#endif

@main @MainActor
private struct CompanionCompat {
    static func pem(_ alternate: Bool) -> String {
        """
        -----BEGIN CERTIFICATE-----
        MIHGMIGsAgE\(alternate ? "C" : "B")MAoGCCqGSM49BAMCMA8xDTALBgNVBAMMBFRlc3QwHhcNMjQwMTAx
        MDAwMDAwWhcNNDkxMjMxMjM1OTU5WjAPMQ0wCwYDVQQDDARUZXN0MFkwEwYHKoZI
        zj0CAQYIKoZIzj0DAQcDQgAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAADAKBggqhkjOPQQDAgMJ
        ADAGAgEBAgEB
        -----END CERTIFICATE-----
        """
    }

    static func wait(_ message: String, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !condition() {
            if ContinuousClock.now >= deadline { throw Failure(description: "timeout awaiting \(message)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    static func main() async {
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) { exit(2) }
        let role = CommandLine.arguments[1], folder = URL(fileURLWithPath: CommandLine.arguments[2])
        do {
            if role == "host" { try await host(folder) } else { try await viewer(folder) }
        } catch {
            print("\(role) failed: \(error)")
            exit(1)
        }
        exit(0)
    }

    static func host(_ folder: URL) async throws {
        let certificate = folder.appendingPathComponent("leaf.pem")
        let companion = HostCompanion(displays: VirtualDisplayManager())
#if FEATURES
        let pushy = Pushy()
        companion.register(pushy)
#endif
        var texts: [String] = []
        companion.clipboard.receive = { text in
            texts.append(text)
            if text == "restart" {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(200))
                    try? pem(true).write(to: certificate, atomically: true, encoding: .utf8)
                    companion.replacingStream()
                    companion.start(certificateURL: certificate)
                }
            }
            return true
        }
        guard companion.pairingCode(address: Loopback.address) != nil else { throw Failure(description: "pairing") }
        try pem(false).write(to: certificate, atomically: true, encoding: .utf8)
        companion.start(certificateURL: certificate)
        try await wait("listener") { companion.boundPort != nil }
        try "\(companion.boundPort!)".write(to: folder.appendingPathComponent("port"), atomically: true, encoding: .utf8)
        let finished = folder.appendingPathComponent("finished").path
        for _ in 0..<5000 where !FileManager.default.fileExists(atPath: finished) {
            try await Task.sleep(for: .milliseconds(10))
        }
        companion.stop()
        guard texts == ["first", "restart", "last"] else { throw Failure(description: "texts \(texts)") }
#if FEATURES
        print("attaches=\(pushy.attaches) pushes=\(pushy.pushes) received=\(pushy.received)")
#else
        print("attaches=0 pushes=0 received=0")
#endif
    }

    /// Ready, and still ready on the same link after the Mac had time to push.
    static func steady(_ viewer: ViewerCompanion, _ step: String) async throws {
        try await wait("ready after \(step)") { viewer.ready }
        let link = viewer.channel
        for _ in 0..<60 {
            try await Task.sleep(for: .milliseconds(10))
            guard viewer.ready, viewer.channel === link else {
                throw Failure(description: "link closed after \(step), state \(viewer.state)")
            }
        }
    }

    static func viewer(_ folder: URL) async throws {
        let file = folder.appendingPathComponent("port")
        try await wait("port") { FileManager.default.fileExists(atPath: file.path) }
        Loopback.port = NWEndpoint.Port(try String(contentsOf: file, encoding: .utf8))
        guard let key = MemoryKey.generate(), key.save(account: MemoryKey.viewerAccount(address: Loopback.address)),
              let first = CompanionMessage.fingerprint(pem: pem(false)),
              let second = CompanionMessage.fingerprint(pem: pem(true)) else { throw Failure(description: "fixture") }
        let viewer = ViewerCompanion()
        var pushed = 0
#if FEATURES
        viewer.onFeature("pushy.v1") { if $0 != nil { pushed += 1 } }
#endif
        func attach(_ fingerprint: String) { viewer.attach(address: Loopback.address, fingerprint: fingerprint) }
        func send(_ text: String) async throws {
            var sent: Bool?
            viewer.sendText(text) { sent = $0 }
            try await wait("receipt for \(text)") { sent != nil }
            guard sent == true else { throw Failure(description: "\(text) not delivered") }
        }

        attach(first)
        try await steady(viewer, "attach")
        // An attach repeated on a live attachment, as the retry loop sends it.
        for _ in 0..<3 { viewer.channel?.send(.attach(fingerprint: first)) }
        try await steady(viewer, "repeated attach")
        try await send("first")
        viewer.pause()
        attach(first)
        try await steady(viewer, "pause")
        viewer.channel?.close()
        try await wait("offline after a lost link") { !viewer.ready }
        try await steady(viewer, "automatic retry")
        viewer.stop()
        try await Task.sleep(for: .milliseconds(200))
        attach(first)
        try await steady(viewer, "reconnect")
        try await send("restart")
        try await Task.sleep(for: .milliseconds(400))
        viewer.pause()
        attach(second)
        try await steady(viewer, "stream restart")
        try await send("last")
        var accepted = false
#if FEATURES
        accepted = viewer.send(["pull": true], to: "pushy.v1")
        try await Task.sleep(for: .milliseconds(100))
#endif
        print("pushed=\(pushed) accepted=\(accepted)")
        viewer.stop()
        try Data().write(to: folder.appendingPathComponent("finished"))
    }
}
