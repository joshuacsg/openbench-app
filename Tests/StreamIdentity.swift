// Optional integration check with flux-host's synthetic QUIC echo endpoint.
import Foundation
import Network

@main
private enum StreamIdentity {
    @MainActor static func main() async throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 3, let port = UInt16(arguments[1]),
              let fingerprint = CompanionMessage.fingerprint(pem: try String(contentsOfFile: arguments[2], encoding: .utf8))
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
    }
}
