// Run with Scripts/test-viewer-auth.sh. The shipping StreamSession, ViewerAuth
// and EngineControl against a harness build of the patched engine, over
// loopback. The engine draws its own picture and records input.
import Foundation
import Network

@main
@MainActor
private enum ViewerAuthTests {
    nonisolated static let paired = ViewerAuth.key(pairing: Data(repeating: 42, count: 32))
    nonisolated static let stranger = ViewerAuth.key(pairing: Data(repeating: 43, count: 32))

    static func main() async throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        proofs()
        try await accepted()
        try await viewOnly()
        try await refused()
        try await revoked()
        try await notRequired()
        try await penWithoutAnswer()
        try await moved()
        try await impostor()
        print("Viewer authentication checks passed")
    }

    // MARK: - Checks

    static func proofs() {
        // RFC 5869 and RFC 2104, computed separately with Python's hmac.
        let exporter = Data(0..<32)
        precondition(paired.hex == "e3a540d1fd8f22db99b4e2c7d5b9733ed594164903e943a3276b93e18a57678a")
        let proof = ViewerAuth.proof(key: paired, role: .viewer, channel: .pixel, exporter: exporter)
        precondition(proof.hex == "cb2f51907f6d6327817f25747e1e5a7ab0aaa4e3a23acf5294629d74d06c78b6")
        func valid(_ proof: Data, key: Data = paired, role: ViewerAuth.Role = .viewer,
                   channel: ViewerAuth.Channel = .pixel, exporter: Data = exporter) -> Bool {
            ViewerAuth.isValid(proof, key: key, role: role, channel: channel, exporter: exporter)
        }
        precondition(valid(proof))
        precondition(!valid(proof, key: stranger) && !valid(proof, role: .host) && !valid(proof, channel: .pen))
        precondition(!valid(proof, exporter: Data(1..<33)) && !valid(proof.dropLast()) && !valid(Data()))
        precondition(ViewerAuth.filePrefix(proof: proof).count == 37)
        let answer = Data([0x02]) + Data(#"{"ViewerAuthResult":{"mac":"\#(proof.base64EncodedString())"}}"#.utf8)
        precondition(ViewerAuth.answer(in: answer) == proof)
        for other in [Data(), Data([0x02]), Data([0x01]) + answer.dropFirst(), ViewerAuth.datagram(proof: proof),
                      Data([0x02]) + Data(#"{"ViewerAuthResult":{"mac":7}}"#.utf8)] {
            precondition(ViewerAuth.answer(in: other) == nil)
        }
        print("Passed derivation, proof and parsing vectors")
    }

    static func accepted() async throws {
        let engine = try await Engine(requiring: paired)
        defer { engine.stop() }
        ViewerAuth.pairedKey = { $0.hasPrefix("127.0.0.1") ? paired : nil }
        for _ in 0..<20 {
            let session = engine.dial()
            // Dialing again at once used to land on the closing connection.
            try await until("not verified: \(session.state)") { session.hostProvedPairing && session.penVerified }
            session.disconnect()
            precondition(!session.hostProvedPairing)
        }
        let session = engine.dial()
        defer { session.disconnect() }
        try await until("no picture") { session.videoReady }
        try await exercise(session, engine, attachment: true)
        print("Passed: 20 of 20 verified on video and pen, then picture, pointer, pen and attachment")
    }

    static func refused() async throws {
        let engine = try await Engine(requiring: paired)
        defer { engine.stop() }
        for (name, key) in [("another pairing", stranger), ("no pairing", nil)] {
            ViewerAuth.pairedKey = { _ in key }
            for _ in 0..<20 {
                let session = engine.dial()
                try await until("\(name) was not refused: \(session.state)") { failure(session) != nil }
                precondition(failure(session)?.hasPrefix("This Mac only accepts paired viewers.") == true,
                             "\(name): \(session.state)")
                precondition(session.retryDate == nil && session.retryAttempt == 0, "\(name) retries")
                precondition(session.canvasSize == .zero && session.availableDisplays.isEmpty && !session.videoReady)
                precondition(session.stats.framesReceived == 0 && session.stats.bytesReceived == 0, "\(name) got data")
                session.disconnect()
            }
        }
        precondition(engine.lines.allSatisfy { !$0.hasPrefix("harness") })
        print("Passed: 20 of 20 with another pairing and 20 of 20 with none, refused with no data and no retry")
    }

    static func revoked() async throws {
        let engine = try await Engine(requiring: paired)
        defer { engine.stop() }
        ViewerAuth.pairedKey = { _ in paired }
        let session = engine.dial()
        try await until("no picture") { session.videoReady }
        engine.control.revoke()
        let start = ContinuousClock.now
        try await until("still connected") { failure(session) != nil }
        let elapsed = ContinuousClock.now - start
        precondition(failure(session)?.hasPrefix("This Mac only accepts") == true && session.retryDate == nil)
        let again = engine.dial()
        try await until("accepted a revoked key") { failure(again) != nil }
        precondition(engine.process.isRunning && engine.failures.isEmpty)
        print("Passed: revoking closed the viewer after \(elapsed) and kept it out")
    }

    static func viewOnly() async throws {
        let engine = try await Engine(requiring: paired)
        defer { engine.stop() }
        ViewerAuth.pairedKey = { _ in paired }
        let session = engine.dial()
        defer { session.disconnect() }
        try await until("no picture") { session.videoReady }
        try await exercise(session, engine, attachment: false)
        engine.control.viewOnly = true
        try await until("not blocked") { engine.control.input == .blocked }

        // A viewer that ignores the notice.
        try await until("picture not current before testing the host input gate") { session.admitInput(hint: false) }
        engine.lines.removeAll()
        let frames = session.stats.framesReceived
        for i in 0..<50 {
            session.sendControl(.mouseMove(x: Int32(i), y: 1, absolute: true))
            session.sendControl(.keyEvent(key: "a", modifiers: 0, pressed: true))
            session.sendStylusSample(pen(1, UInt32(i)))
        }
        let sent = await send(session)
        precondition(!sent, "a blocked attachment reported success")
        try await until("picture stopped") { session.stats.framesReceived > frames + 30 }
        precondition(engine.lines.allSatisfy { !$0.hasPrefix("harness") }, "\(engine.lines)")

        // One that respects it doesn't send at all.
        session.hostBlocksInput = true
        precondition(!session.acceptsViewerInput(.keyEvent(key: "a", modifiers: 0, pressed: false)))
        session.hostBlocksInput = false
        engine.control.viewOnly = false
        try await until("not allowed") { engine.control.input == .allowed }
        try await exercise(session, engine, attachment: false)
        print("Passed: View only stopped pointer, keys, pen and attachments, kept the picture, and lifted again")
    }

    /// An engine that doesn't ask, like every older one.
    static func notRequired() async throws {
        let engine = try await Engine(requiring: nil)
        defer { engine.stop() }
        ViewerAuth.pairedKey = { _ in paired }
        let session = engine.dial()
        defer { session.disconnect() }
        try await until("no picture") { session.videoReady }
        try await Task.sleep(for: .seconds(4))
        precondition(session.state == .connected && !session.hostProvedPairing)
        try await exercise(session, engine, attachment: true)
        print("Passed: an engine that doesn't ask for proof still works, and isn't called verified")
    }

    /// Pressure and tilt don't wait for an answer that never comes.
    static func penWithoutAnswer() async throws {
        let engine = try await Engine(requiring: nil)
        defer { engine.stop() }
        ViewerAuth.pairedKey = { _ in paired }
        var slowest = Duration.zero
        for _ in 0..<5 {
            let session = engine.dial()
            try await until("no picture") { session.videoReady }
            let picture = ContinuousClock.now
            try await until("the pen waits for an answer") { session.penOpen || ContinuousClock.now - picture > .seconds(1) }
            precondition(session.penOpen && session.awaitsAnswer, "pen opened only after giving up")
            slowest = max(slowest, ContinuousClock.now - picture)
            try await until("no presented picture for pen") { session.admitInput(hint: false) }
            engine.lines.removeAll()
            var seq: UInt32 = 0
            try await until("no pen in \(engine.lines)") {
                seq += 1
                session.sendStylusSample(pen(seq == 1 ? 1 : 2, seq))
                return engine.has("harness pen")
            }
            session.sendStylusSample(pen(3, seq + 1))
            precondition(!engine.has("harness hid"), "a pen sample went as a mouse event")

            // An answer that arrives after the first picture still counts.
            session.deliver(answer: session.hostProof)
            precondition(session.hostProvedPairing && !session.penOpen && session.provesPen)
            session.disconnect()
        }
        print("Passed: with no answer the pen was ready at most \(slowest) after the picture, 5 of 5")
    }

    /// The Mac has a new address, so its key is saved under another one.
    static func moved() async throws {
        let engine = try await Engine(requiring: paired)
        defer { engine.stop() }
        let mac = CompanionKey(Data(repeating: 42, count: 32))!, other = CompanionKey(Data(repeating: 43, count: 32))!
        var saved = ["other": other, "mac": mac]
        let pairings = ViewerPairings(accounts: { ["other", "mac", "127.0.0.1"] }, load: { saved[$0] },
                                      save: { saved[$1] = $0; return true }, remove: { saved.removeValue(forKey: $0) != nil })
        ViewerAuth.pairedKey = { pairings.proofKey($0) }
        ViewerAuth.pairedKeys = { pairings.proofKeys() }
        ViewerAuth.foundMac = { pairings.learn($1, at: $0) }
        defer { (ViewerAuth.pairedKeys, ViewerAuth.foundMac) = ({ [] }, { _, _ in }) }

        let away = engine.dial()
        try await until("not verified at a new address: \(away.state)") { away.videoReady && away.penVerified }
        precondition(away.hostProvedPairing && saved["127.0.0.1"] == mac, "the new address wasn't kept")
        away.disconnect()

        // Another Mac's key at this address is tried first, and kept.
        saved["127.0.0.1"] = other
        let swapped = engine.dial()
        try await until("not verified past another Mac's key: \(swapped.state) \(swapped.summary)") { swapped.videoReady && swapped.penVerified }
        precondition(saved["127.0.0.1"] == other && saved["mac"] == mac)
        swapped.disconnect()

        // No saved key fits: refused once each, then the same message as ever.
        saved = ["other": other]
        let lost = engine.dial()
        try await until("not refused: \(lost.state)", within: .seconds(12)) { failure(lost) != nil }
        precondition(failure(lost)?.hasPrefix("This Mac only accepts paired viewers.") == true && lost.retryDate == nil)
        precondition(lost.stats.framesReceived == 0 && saved == ["other": other])
        print("Passed: a paired Mac was recognized at an address it wasn't paired at, and no key was replaced")
    }

    /// Something that answers without the key: noise, nothing, or the viewer's
    /// own proof sent back.
    static func impostor() async throws {
        let engine = try await Engine(requiring: nil)
        defer { engine.stop() }
        ViewerAuth.pairedKey = { _ in paired }
        for forge in [{ _ in Data(repeating: 0, count: 32) }, { _ in Data() }, { $0.ownProof }] as [(StreamSession) -> Data] {
            let session = engine.dial()
            try await until("not connected") { session.state == .connected }
            session.deliver(answer: forge(session))
            precondition(failure(session) == "This Mac couldn’t prove it’s the one you paired.", "\(session.state)")
            precondition(session.retryDate == nil && !session.hostProvedPairing)
        }
        print("Passed: a forged or reflected answer ends the connection without a retry")
    }

    // MARK: - Harness

    static func pen(_ phase: UInt8, _ seq: UInt32) -> StylusSampleData {
        StylusSampleData(strokeId: 1, seq: seq, phase: phase, x: 5, y: 5, pressure: 0.5,
                         tiltX: 0, tiltY: 0, predicted: false, timestampUs: 0)
    }

    static func send(_ session: StreamSession) async -> Bool {
        await withCheckedContinuation { done in
            session.sendClipboardBlob(ClipboardBlobData(kind: .file, uti: "public.data", filename: "a.bin",
                                                        data: Data(repeating: 7, count: 4096))) { done.resume(returning: $0) }
        }
    }

    static func exercise(_ session: StreamSession, _ engine: Engine, attachment: Bool) async throws {
        try await until("no presented picture for input: \(session.summary)") { session.admitInput(hint: false) }
        engine.lines.removeAll()
        // Datagrams can be lost, so repeat until each kind has arrived once.
        try await until("no pointer in \(engine.lines)") {
            session.sendViewerInput(.mouseMove(x: 3, y: 4, absolute: true))
            return engine.has("harness hid MouseMove")
        }
        var seq: UInt32 = 0
        try await until("no pen in \(engine.lines)") {
            seq += 1
            session.sendStylusSample(pen(seq == 1 ? 1 : 2, seq))
            return engine.has("harness pen")
        }
        session.sendStylusSample(pen(3, seq + 1))
        if attachment {
            let sent = await send(session)
            precondition(sent, "attachment failed")
            try await until("no attachment in \(engine.lines)") { engine.has("harness pasteboard 4096 bytes") }
        }
    }

    static func failure(_ session: StreamSession) -> String? {
        if case .failed(let message) = session.state { return message }
        return nil
    }

    @MainActor
    final class Engine {
        let control = EngineControl(defaults: VolatileDefaults())
        let process = Process()
        var lines: [String] = []
        var failures: [String] = []
        private var partial = Data()

        init(requiring key: Data?) async throws {
            let binary = CommandLine.arguments[1]
            let work = CommandLine.arguments[2]
            control.viewerKey = { key }
            control.pairedOnly = key != nil
            control.onFailure = { [weak self] in self?.failures.append($0) }
            try await until("no help text") { [control] in control.check(binary: binary) != nil }
            precondition(control.prepare(binary: binary, resume: {}) == .ready)
            process.executableURL = URL(fileURLWithPath: binary)
            process.arguments = ["stream", "--fps", "30", "--pixel-bind", "127.0.0.1:0", "--pen-bind", "127.0.0.1:0",
                                 "--cert-out", "\(work)/\(UUID().uuidString).pem"]
            process.environment = ProcessInfo.processInfo.environment.merging(["RUST_LOG": "warn"]) { $1 }
            let output = Pipe()
            process.standardOutput = output
            output.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                guard !data.isEmpty else { handle.readabilityHandler = nil; return }
                Task { @MainActor in self?.receive(data) }
            }
            control.configure(process)
            try process.run()
            do {
                control.started(process)
                try await until("engine did not start") { [control] in
                    control.input == .allowed && self.port("pixel listen") != nil && self.port("pen   listen") != nil
                }
            } catch {
                stop()
                throw error
            }
        }

        private func receive(_ data: Data) {
            control.receive(data)
            partial.append(data)
            while let end = partial.firstIndex(of: 0x0A) {
                lines.append(String(decoding: partial[partial.startIndex..<end], as: UTF8.self))
                partial = Data(partial[partial.index(after: end)...])
            }
            if let pixel = port("pixel listen") { pixelPort = pixel }
            if let pen = port("pen   listen") { penPort = pen }
        }

        private var pixelPort: UInt16 = 0
        private var penPort: UInt16 = 0

        private func port(_ label: String) -> UInt16? {
            lines.first { $0.contains(label) }?.split(separator: ":").last.flatMap { UInt16($0.trimmingCharacters(in: .whitespaces)) }
        }

        func has(_ prefix: String) -> Bool { lines.contains { $0.hasPrefix(prefix) } }

        func dial() -> StreamSession {
            let session = StreamSession()
            session.persistsStreamSettings = false
            // This check has no Metal drawable. Present each decoded frame
            // immediately, preserving its real capture time and the input gate.
            session.onDecodedFrame = { [weak session] _, captureUs in
                session?.picturePresented(captureUs: captureUs, at: ProcessInfo.processInfo.systemUptime)
            }
            session.connect(host: "127.0.0.1", port: pixelPort, penPort: penPort)
            return session
        }

        func stop() {
            control.detach()
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
    }
}

private extension StreamSession {
    var ownProof: Data {
        ViewerAuth.proof(key: ViewerAuth.pairedKey("")!, role: .viewer, channel: .pixel,
                         exporter: ViewerAuth.exporter(of: pixelConnection!)!)
    }
    var hostProof: Data {
        ViewerAuth.proof(key: ViewerAuth.pairedKey("")!, role: .host, channel: .pixel,
                         exporter: ViewerAuth.exporter(of: pixelConnection!)!)
    }
    var summary: String {
        "picture \(videoReady), video \(String(describing: pixelProof?.outcome)), pen \(String(describing: penProof?.outcome)), retries \(retryAttempt)"
    }
    var penOpen: Bool { penReady }
    var awaitsAnswer: Bool { pixelProof != nil && pixelProof?.outcome == nil }
    var provesPen: Bool { penProof != nil }
    var penVerified: Bool { penReady && penProof?.outcome == .verified }
    func deliver(answer: Data) { pixelProof!.receive(answer) }
}

/// Settings that never reach the disk.
private final class VolatileDefaults: UserDefaults {
    private var values: [String: Bool] = [:]
    override func bool(forKey key: String) -> Bool { values[key] ?? false }
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
}

private extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

private struct Timeout: Error, CustomStringConvertible { let description: String }

@MainActor
private func until(_ message: @autoclosure () -> String, within limit: Duration = .seconds(8), _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: limit)
    while !condition() {
        guard ContinuousClock.now < deadline else { throw Timeout(description: message()) }
        try await Task.sleep(for: .milliseconds(10))
    }
}
