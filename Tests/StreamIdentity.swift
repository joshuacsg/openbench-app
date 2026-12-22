// Optional integration check with flux-host's synthetic QUIC echo endpoint.
/// Same file as the session, see Scripts/test-stream-identity.sh.
private extension StreamSession {
    var dialed: Bool { pixelConnection != nil }
    var dialingPen: Bool { penConnection != nil }
    var penLive: Bool { penReady }
}

@main
private enum StreamIdentity {
    @MainActor static func main() async throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 5, let port = UInt16(arguments[1]), let otherPort = UInt16(arguments[3]),
              let fingerprint = CompanionMessage.fingerprint(pem: try String(contentsOfFile: arguments[2], encoding: .utf8)),
              let other = CompanionMessage.fingerprint(pem: try String(contentsOfFile: arguments[4], encoding: .utf8)),
              fingerprint != other
        else { fatalError("Expected an echo port and public PEM") }
        let session = StreamSession()
        session.persistsStreamSettings = false
        session.isDecodePaused = true
        session.connect(host: "127.0.0.1", port: port, penPort: port)
        defer { session.disconnect() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(6))
        while session.state == .connecting && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        guard session.state == .connected else {
            print("Echo connection did not become ready", session.state)
            exit(1)
        }
        guard session.remoteHostIP?.hasPrefix("127.0.0.1") == true else {
            print("Missing the resolved loopback endpoint")
            exit(1)
        }
        guard session.connectedPeerFingerprint == fingerprint else {
            print("Peer certificate metadata did not match the echo server")
            exit(1)
        }
        session.disconnect()
        precondition(session.connectedPeerFingerprint == nil && session.remoteHostIP == nil)
        print("Live QUIC echo identity and disconnect cleanup passed")
        try await verification(port, fingerprint, otherPort, other)
        try await pen(port, otherPort)
    }

    @MainActor static func open(_ port: UInt16, pen: UInt16) async throws -> StreamSession {
        let session = StreamSession()
        session.persistsStreamSettings = false
        session.isDecodePaused = true
        session.connect(host: "127.0.0.1", port: port, penPort: pen)
        try await wait("connection", for: .seconds(6)) { session.state == .connected }
        return session
    }

    @MainActor static func wait(_ what: String, for limit: Duration, until done: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: limit)
        while !done() {
            guard ContinuousClock.now < deadline else { print("Timed out waiting for", what); exit(1) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// What the paired Mac would answer, applied to two live connections.
    @MainActor static func verification(_ port: UInt16, _ ours: String, _ otherPort: UInt16, _ other: String) async throws {
        for (target, matches) in [(port, true), (otherPort, false)] {
            let session = StreamSession()
            session.persistsStreamSettings = false
            session.isDecodePaused = true
            session.requiresIdentity = { $0?.hasPrefix("127.0.0.1") == true }
            session.connect(host: "127.0.0.1", port: target, penPort: target)
            let dialed = ContinuousClock.now
            try await wait("held connection", for: .seconds(6)) { session.state == .connected }
            precondition(session.identity.phase == .checking && !session.acceptsViewerInput(.textInput(text: "a")))
            // The paired Mac knows only its own certificate.
            let presented = session.connectedPeerFingerprint!
            precondition(presented == (matches ? ours : other))
            session.identify(presented == ours ? .verified : .mismatch, for: presented)
            if matches {
                precondition(session.identity.phase == .verified && session.state == .connected)
                precondition(dialed.duration(to: .now) < .seconds(2), "verification took too long")
            } else {
                guard case .failed = session.state else { preconditionFailure("another Mac stayed connected") }
                try await Task.sleep(for: .milliseconds(1500))
                precondition(session.identity.phase == .mismatch && session.retryDate == nil && !session.dialed)
            }
            session.disconnect()
        }
        print("Live QUIC match verified, and a second process with another certificate was rejected without a retry")
    }

    @MainActor static func pen(_ port: UInt16, _ otherPort: UInt16) async throws {
        let session = try await open(port, pen: port)
        try await wait("pen connection", for: .seconds(6)) { session.penLive }
        session.disconnect()
        let crossed = try await open(port, pen: otherPort)
        try await wait("foreign pen connection to be dropped", for: .seconds(6)) { !crossed.dialingPen }
        precondition(!crossed.penLive && crossed.state == .connected)
        var sent: [Bool] = []
        crossed.sendClipboardBlob(ClipboardBlobData(kind: .file, uti: "public.data", filename: "a", data: Data([1]))) {
            sent.append($0)
        }
        try await wait("foreign attachment refusal", for: .seconds(6)) { sent == [false] }
        crossed.disconnect()
        print("Live pen and attachment connections with another certificate were dropped")
    }
}
