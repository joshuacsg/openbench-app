// Loopback only. No screen capture, microphone use, Keychain writes or saved credentials.
import Foundation
import Network

@main
@MainActor
struct CompanionLinkTests {
    static func main() async throws {
        guard let key = CompanionKey.generate() else { fatalError("Random key generation failed") }
        let code = key.code(address: "192.0.2.1")
        precondition(CompanionKey.parse(code)?.key == key)
        precondition(CompanionKey.parse(code)?.address == "192.0.2.1")
        precondition(CompanionKey.parse(key.code(address: ""))?.key == key)
        precondition(CompanionKey.parse(String(code.dropLast())) == nil)
        precondition(CompanionKey.parse(key.code(address: "invalid")) == nil)
        precondition(CompanionKey.parse("https://example.org") == nil)
        precondition(CompanionKey(Data(repeating: 1, count: 24)) == nil)
        let digest = String(repeating: "af", count: 32)
        precondition(CompanionMessage.validFingerprint(digest))
        precondition(!CompanionMessage.validFingerprint(digest + "00"))
        precondition(!CompanionMessage.validFingerprint(String(repeating: "z", count: 64)))
        precondition(CompanionMessage.fingerprint(pem: "not a certificate") == nil)
        let packets: [CompanionMessage] = [
            .attach(fingerprint: digest), .pause, .listCommands, .commands(bundleID: "dev", paths: [["File", "New"]]),
            .runMenu(bundleID: "dev", path: ["File", "New"]), .moveWindow(displayID: nil),
            .moveWindow(displayID: 12), .resize(longEdge: 1280, aspect: 1.25), .restore,
            .listen(enabled: true, quiet: true), .microphone(enabled: false, useAsDefault: false),
            .issue(.differentStream), .status(CompanionStatus(appName: "Editor", displayID: 37)),
            .clipboard(id: UUID(), text: "Español · 你好"), .clipboardReceipt(id: UUID(), copied: true),
            .pcm(Data(repeating: 7, count: 4800)),
            .feature(name: "sample.v1", payload: Data("{\"value\":1}".utf8)),
            .feature(name: "a", payload: Data()),
            .status(CompanionStatus(features: ["sample.v1"]))
        ]
        for message in packets {
            let frame = message.frame()!
            let size = Int(frame.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.bigEndian)
            precondition(size == frame.count - 4)
            precondition(CompanionMessage.decode(frame.dropFirst(4)) == message)
        }
        for length in [0, 1, 19, 4802] {
            precondition(CompanionMessage.pcm(Data(repeating: 1, count: length)).frame() == nil)
        }
        precondition(CompanionMessage.decode(Data([2, 1, 2])) == nil)
        precondition(CompanionMessage.decode(Data([1, 1])) == nil)
        precondition(CompanionMessage.decode(Data([0, 255])) == nil)
        precondition(CompanionMessage.resize(longEdge: 1280, aspect: .infinity).frame() == nil)
        precondition(CompanionMessage.attach(fingerprint: String(repeating: "0", count: 140_000)).frame() == nil)

        // Names are a fixed alphabet and payloads are bounded in both directions.
        for name in ["", "Sample", "a b", "é", String(repeating: "a", count: 41)] {
            precondition(CompanionMessage.feature(name: name, payload: Data()).frame() == nil)
        }
        let large = Data(repeating: 1, count: CompanionMessage.maximumFeaturePayload + 1)
        precondition(CompanionMessage.feature(name: "a", payload: large).frame() == nil)
        let forged = Data([0]) + (try JSONEncoder().encode(CompanionMessage.feature(name: "A B", payload: Data())))
        precondition(CompanionMessage.decode(forged) == nil)
        // A Mac that predates features sends no list at all.
        let legacy = Data("{\"bundleID\":\"\",\"appName\":\"\",\"textFocused\":false,\"accessibility\":false,\"supportsDisplay\":false,\"supportsQuiet\":false,\"supportsMicrophone\":false,\"listening\":false,\"quiet\":false,\"microphone\":false,\"defaultInput\":false}".utf8)
        let older = try JSONDecoder().decode(CompanionStatus.self, from: legacy)
        precondition(older.features == nil)

        try await exchange(key: key, messages: packets)
        print("Companion pairing, framing, loopback TLS, ordered audio and teardown passed")
    }

    static func exchange(key: CompanionKey, messages: [CompanionMessage]) async throws {
        let parameters = CompanionLink.parameters(key: key)
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters)
        let pair = Pair()
        listener.newConnectionHandler = { connection in
            MainActor.assumeIsolated {
                let host = CompanionLink(connection)
                pair.host = host
                host.onMessage = { [weak host] message in host?.send(message) }
                host.onClose = { [weak pair] in pair?.hostClosed = true }
                host.start()
            }
        }
        listener.stateUpdateHandler = { state in
            if case .ready = state { MainActor.assumeIsolated { pair.listening = true } }
        }
        listener.start(queue: .main)
        defer { listener.cancel() }
        try await eventually { pair.listening && listener.port != nil }
        let options = CompanionLink.parameters(key: key)
        options.requiredInterfaceType = .loopback
        let client = CompanionLink(NWConnection(host: "127.0.0.1", port: listener.port!,
                                                 using: options))
        client.onMessage = { pair.received.append($0) }
        client.onReady = { [weak client] in messages.forEach { client?.send($0) } }
        client.onClose = { pair.closes += 1 }
        client.start()
        try await eventually { pair.received.count == messages.count || pair.closes != 0 }
        precondition(pair.received == messages && client.ready)
        client.close()
        client.close()
        try await eventually { pair.hostClosed }
        precondition(pair.closes == 1 && !client.ready)
    }

    @MainActor final class Pair {
        var host: CompanionLink?
        var listening = false
        var hostClosed = false
        var closes = 0
        var received: [CompanionMessage] = []
    }

    static func eventually(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            precondition(ContinuousClock.now < deadline, "Loopback timed out")
            try await Task.sleep(for: .milliseconds(15))
        }
    }
}
