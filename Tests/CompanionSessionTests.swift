// Run with Scripts/test-companion-session.sh. Appended to temporary copies of
// HostCompanion and ViewerCompanion. Device state lives entirely in the
// in-memory fakes below. No mock transport or direct receive().
import Foundation
import Network

@MainActor
enum Loopback {
    static let address = "127.0.0.1"
    static var port: NWEndpoint.Port!

    static func parameters(key: MemoryKey) -> NWParameters {
        let options = CompanionLink.parameters(key: key.value)
        options.requiredInterfaceType = .loopback
        return options
    }
}

@MainActor
struct MemoryKey {
    private static var accounts: [String: Self] = [:]
    let value: CompanionKey

    static func generate() -> Self? { CompanionKey(Data(repeating: 42, count: 32)).map(Self.init) }
    static func viewerAccount(address: String) -> String { "viewer-\(address)" }
    static func load(account: String) -> Self? { accounts[account] }
    static func remove(account: String) -> Bool { accounts.removeValue(forKey: account) != nil }
    func save(account: String) -> Bool { Self.accounts[account] = self; return true }
    func code(address: String) -> String { value.code(address: address) }
}

@MainActor
final class MemoryDefaults {
    static let standard = MemoryDefaults()
    var values: [String: Bool] = [:]
    func bool(forKey key: String) -> Bool { values[key] ?? false }
    func set(_ value: Bool, forKey key: String) { values[key] = value }
    func removeObject(forKey key: String) { values[key] = nil }
}

enum NSApplication {
    static let willTerminateNotification = Notification.Name("SyntheticHostTermination")
}

@MainActor
enum UIAccessibility {
    enum Notification { case announcement }
    static var announcements: [String] = []
    static func post(notification: Notification, argument: String) { announcements.append(argument) }
}

@MainActor
final class KeyClicks {
    static let shared = KeyClicks()
    var isMuted = false
}

@MainActor
final class InputManager {
    var events: [String] = []
    func keyDown(_ key: String, modifiers: UInt16) { events.append("down \(modifiers) \(key)") }
    func keyUp(_ key: String, modifiers: UInt16) { events.append("up \(modifiers) \(key)") }
}

@MainActor
func AXIsProcessTrusted() -> Bool { MacCommands.trusted }

@MainActor
struct MacCommands {
    static var trusted = true
    static var app = (bundleID: "com.apple.Safari", name: "Safari", textFocused: false)
    static let paths = [["File", "New Tab"], ["View", "Zoom", "Zoom In"]]
    static var runs: [ViewerShortcut] = []
    static var moves: [UInt32?] = []

    func context() -> (bundleID: String, name: String, textFocused: Bool) { Self.app }
    func commands() -> [[String]] { Self.paths }
    func run(path: [String], bundleID: String) throws { Self.runs.append(.menu(path, bundle: bundleID)) }
    func moveWindow(to id: UInt32) throws { Self.moves.append(id) }
    func moveWindowToNextDisplay() throws { Self.moves.append(nil) }
}

@MainActor
final class VirtualDisplayManager {
    let isSupported = true
    let id: UInt32 = 71
    var isAdaptive = false
    var sizes: [(edge: Int, aspect: Double)] = []
    var restores = 0

    func beginAdaptiveDisplay(longEdge: Int, aspect: Double) throws -> UInt32 {
        sizes.append((longEdge, aspect))
        isAdaptive = true
        return id
    }

    func endAdaptiveDisplay() {
        if isAdaptive { restores += 1 }
        isAdaptive = false
    }
}

@MainActor
final class MicrophoneOutput {
    let isInstalled = true
    var onDeviceLost: (() -> Void)?
    var starts: [Bool] = []
    var active = false
    var received: [Data] = []
    func start(useAsDefault: Bool) throws { starts.append(useAsDefault); active = true }
    func push(_ bytes: Data) { received.append(bytes) }
    func stop() { active = false }
}

@MainActor
final class MacAudioSource {
    var onInterruption: ((Error?) -> Void)?
    var emit: ((Data) -> Void)?
    var quiet = false
    func start(quiet: Bool, send: @escaping (Data) -> Void) async throws {
        self.quiet = quiet
        emit = send
    }
    func stop() { emit = nil; quiet = false }
}

@MainActor
final class ViewerAudio {
    var onInterruption: ((Error?) -> Void)?
    var emit: ((Data) -> Void)?
    var starts = 0
    var playing = false
    var received: [Data] = []
    func startListening() throws { playing = true }
    func stopListening() { playing = false }
    func play(_ bytes: Data) { received.append(bytes) }
    func startMicrophone(send: @escaping (Data) -> Void) async throws { starts += 1; emit = send }
    func stopMicrophone() { emit = nil }
    func stop() { stopMicrophone(); stopListening() }
}

private extension HostCompanion {
    var boundPort: NWEndpoint.Port? {
        guard let port = listener?.port, port != .any else { return nil }
        return port
    }
    var peer: CompanionLink? { link }
    var source: MacAudioSource { audio }
    var sink: MicrophoneOutput { output }
    var canResize: Bool { lastResize.map { $0.duration(to: .now) >= .milliseconds(450) } ?? true }
    var hasLease: Bool { attachment.deadline != nil }
    var idle: Bool {
        link == nil && pending.isEmpty && updating == nil && startingAudio == nil && !connected
    }
    var stopped: Bool { idle && listener == nil && readingCertificate == nil && !streaming }
}

private extension ViewerCompanion {
    func injectStaleStatus(_ value: CompanionStatus) { receive(.status(value)) }
    var device: ViewerAudio { audio }
    var channel: CompanionLink? { link }
    var context: ShortcutContext {
        ShortcutContext(bundle: status.bundleID, manual: .general, paths: menuPaths)
    }
}

private struct Sample: Codable, Equatable { var value: Int }

private final class SampleFeature: HostFeature {
    static let name = "sample.v1"
    var reply: HostFeatureReply?
    var received: [Sample] = []
    var attaches = 0
    var detaches = 0
    func attached(_ reply: HostFeatureReply) { self.reply = reply; attaches += 1 }
    func receive(_ payload: Data) {
        guard let value = try? JSONDecoder().decode(Sample.self, from: payload) else { return }
        received.append(value)
        reply?.send(Sample(value: value.value * 2))
    }
    func detached() { detaches += 1 }
}

private struct Failure: Error, CustomStringConvertible {
    let description: String
}

@main @MainActor
private final class CompanionSessionTests {
    let displays = VirtualDisplayManager()
    lazy var host = HostCompanion(displays: displays)
    let viewer = ViewerCompanion()
    let sample = SampleFeature()
    /// In memory. The shared one writes the app's own defaults.
    var remembered: [String] = []
    lazy var verified = VerifiedHosts(load: { [] }, save: { [unowned self] in remembered = $0 })
    var verdicts: [HostIdentity.Verdict] = []
    var asked: [String] = []
    let certificate = URL(fileURLWithPath: CommandLine.arguments[1])
    // Parsing fixture only. Zero EC point and dummy signature, no private key.
    var alternateSerial = false
    var pem: String {
        """
        -----BEGIN CERTIFICATE-----
        MIHGMIGsAgE\(alternateSerial ? "C" : "B")MAoGCCqGSM49BAMCMA8xDTALBgNVBAMMBFRlc3QwHhcNMjQwMTAx
        MDAwMDAwWhcNNDkxMjMxMjM1OTU5WjAPMQ0wCwYDVQQDDARUZXN0MFkwEwYHKoZI
        zj0CAQYIKoZIzj0DAQcDQgAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAADAKBggqhkjOPQQDAgMJ
        ADAGAgEBAgEB
        -----END CERTIFICATE-----
        """
    }
    var fingerprint: String { CompanionMessage.fingerprint(pem: pem) ?? "" }
    let landscape = AdaptiveRequest(size: CGSize(width: 800, height: 500), longEdge: 1280, followsViewport: true)!
    let portrait = AdaptiveRequest(size: CGSize(width: 500, height: 800), longEdge: 960, followsViewport: true)!

    static func main() async {
        // Independent of the main actor, so a stalled callback cannot hang CI.
        DispatchQueue.global().asyncAfter(deadline: .now() + 110) {
            FileHandle.standardError.write(Data("Companion session watchdog expired\n".utf8))
            exit(2)
        }
        let test = CompanionSessionTests()
        do {
            try await test.run()
            print("Companion sessions passed (loopback TLS, actions, clipboard, display, media, teardown)")
        } catch {
            FileHandle.standardError.write(Data("Companion session failed: \(error)\n".utf8))
            exit(1)
        }
    }

    func check(_ condition: Bool, _ message: String, line: Int = #line) throws {
        if !condition { throw Failure(description: "line \(line): \(message)") }
    }

    func wait(_ message: String, line: Int = #line, timeout: Duration = .seconds(5), until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !condition() {
            if ContinuousClock.now >= deadline {
                throw Failure(description: "line \(line): timeout awaiting \(message), viewer \(viewer.state) \(viewer.status), host \(host.status) \(host.notice ?? "")")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func run() async throws {
        defer { viewer.stop(); host.stop() }
        try check(!fingerprint.isEmpty, "invalid PEM fixture")
        try pem.write(to: certificate, atomically: true, encoding: .utf8)
        host.register(sample)
        viewer.verifiedHosts = verified
        viewer.onIdentity = { [unowned self] in verdicts.append($0); asked.append($1) }
        try await pair()
        try await features()
        try await identity()
        try await busyIdentity()
        try await copyText()
        try await actions()
        try await adaptive()
        try await media()
        try await restart()
        try await disconnect()
        try await leaseExpiry()
        try await directReplacement()
        try await terminate()
    }

    /// A second paired device: same key, same address, its own identity state.
    func secondViewer(_ record: @escaping (HostIdentity.Verdict, String) -> Void) -> ViewerCompanion {
        let other = ViewerCompanion()
        other.verifiedHosts = VerifiedHosts(load: { [] }, save: { _ in })
        other.onIdentity = record
        return other
    }

    func identity() async throws {
        let account = MemoryKey.viewerAccount(address: Loopback.address)
        try check(!verdicts.isEmpty && Set(asked) == [fingerprint] && verdicts.allSatisfy { $0 == .verified } &&
                  remembered == [account], "attach verdict \(verdicts)")
        verdicts = []
        try check(viewer.requiresIdentity(Loopback.address) && !viewer.requiresIdentity("10.0.0.1") &&
                  !viewer.requiresIdentity(nil), "identity policy")
        viewer.pause()
        try await attach()
        try check(verdicts == [.verified], "a reconnect was not verified again")

        // The Mac denies a certificate it does not serve, through every retry.
        let foreign = String(repeating: "c", count: 64)
        viewer.pause()
        verdicts = []
        asked = []
        viewer.attach(address: Loopback.address, fingerprint: foreign)
        try await wait("mismatch", timeout: .seconds(8)) { !verdicts.isEmpty }
        try check(verdicts == [.mismatch] && asked == [foreign], "foreign certificate \(verdicts)")
        // The stream view pauses on the disconnect that follows. No retry survives it.
        viewer.pause()
        try await Task.sleep(for: .milliseconds(1300))
        try check(viewer.channel == nil && verdicts == [.mismatch], "retried after a mismatch")
        try await wait("released link") { host.idle }

        // A Mac that has not read its certificate yet must not deny it.
        let old = fingerprint
        host.replacingStream()
        verdicts = []
        viewer.attach(address: Loopback.address, fingerprint: old)
        try await Task.sleep(for: .milliseconds(1200))
        try check(verdicts.isEmpty && !viewer.ready, "answered without a certificate")
        host.start(certificateURL: certificate)
        try await wait("late certificate") { viewer.ready }
        try check(verdicts == [.verified], "late certificate \(verdicts)")

        // Blocking the paired link: an address that needs verification says so.
        viewer.stop()
        try await wait("released link") { host.idle }
        let port = Loopback.port
        Loopback.port = 9 // Discard. Nothing listens there on this Mac.
        verdicts = []
        viewer.attach(address: Loopback.address, fingerprint: fingerprint)
        try await wait("unreachable", timeout: .seconds(9)) { !verdicts.isEmpty }
        try check(verdicts == [.unreachable(.link)], "blocked link \(verdicts)")
        Loopback.port = port
        viewer.verifyAgain()
        try check(verdicts == [.unreachable(.link), .checking], "manual retry \(verdicts)")
        try await wait("recovered link") { viewer.ready }
        try check(verdicts.last == .verified, "recovery \(verdicts)")

        // The key is gone, but the address was verified before.
        let key = MemoryKey.load(account: account)
        _ = MemoryKey.remove(account: account)
        viewer.stop()
        verdicts = []
        try check(viewer.requiresIdentity(Loopback.address), "a missing key switched the check off")
        viewer.attach(address: Loopback.address, fingerprint: fingerprint)
        try check(verdicts == [.unreachable(.pairingMissing)] && viewer.state == .offline && viewer.channel == nil,
                  "missing key \(verdicts)")
        _ = key?.save(account: account)
        try await wait("released link") { host.idle }
        viewer.verifyAgain()
        try await wait("restored key") { viewer.ready }
        verdicts = []
        asked = []
    }

    func busyIdentity() async throws {
        var heard: [HostIdentity.Verdict] = []
        let other = secondViewer { verdict, _ in heard.append(verdict) }
        defer { other.stop() }
        other.attach(address: Loopback.address, fingerprint: fingerprint)
        try await wait("busy Mac answering") { !heard.isEmpty }
        try check(heard == [.verified] && other.state == .busy && other.channel == nil, "busy match \(heard)")
        try check(viewer.ready && host.connected, "the question displaced the attached viewer")
        other.stop()
        heard = []
        other.attach(address: Loopback.address, fingerprint: String(repeating: "c", count: 64))
        try await wait("busy Mac denying", timeout: .seconds(9)) { !heard.isEmpty }
        try check(heard == [.mismatch] && other.channel == nil, "busy mismatch \(heard)")
        other.stop()

        // On the wire: busy first, then one answer, then the Mac hangs up.
        var packets: [CompanionMessage] = []
        var closed = false
        let raw = try rawLink()
        raw.onReady = { [unowned self] in
            raw.send(.attach(fingerprint: fingerprint))
            raw.send(.attach(fingerprint: fingerprint))
            raw.send(.moveWindow(displayID: 666))
        }
        raw.onMessage = { packets.append($0) }
        raw.onClose = { closed = true }
        raw.start()
        try await wait("busy exchange") { closed }
        let answer = try JSONEncoder().encode(HostIdentityAnswer(fingerprint: fingerprint, matches: true))
        try check(packets.count == 2 && packets.first == .issue(.busy), "busy order \(packets)")
        guard case .feature(HostIdentityAnswer.feature, let payload)? = packets.last else {
            throw Failure(description: "no answer")
        }
        try check(try JSONDecoder().decode(HostIdentityAnswer.self, from: payload) ==
                  JSONDecoder().decode(HostIdentityAnswer.self, from: answer), "answer contents")
        try check(!MacCommands.moves.contains(666), "a busy viewer reached the controls")

        // A viewer that predates the answer hangs up on busy, as it always did.
        let older = try rawLink()
        packets = []
        older.onReady = { [unowned self] in older.send(.attach(fingerprint: fingerprint)) }
        older.onMessage = { packets.append($0); if $0 == .issue(.busy) { older.close() } }
        older.start()
        try await Task.sleep(for: .milliseconds(400))
        try check(packets == [.issue(.busy)] && viewer.ready, "older viewer")

        try await olderBusyMac(other) { heard }

        // A Mac that has not read its new certificate stays silent after busy.
        // Silence is not proof, and the check goes on without the person.
        let certificateURL = certificate
        viewer.pause()
        try await wait("paused host") { !host.connected }
        host.replacingStream()
        heard = []
        other.attach(address: Loopback.address, fingerprint: fingerprint)
        try await wait("silent Mac") { !heard.isEmpty }
        try check(heard == [.unreachable(.busy)], "silence \(heard)")
        host.start(certificateURL: certificateURL)
        try await wait("late answer", timeout: .seconds(9)) { heard.last == .verified }
        try check(Set(heard.map(String.init(describing:))).count == 2, "late answer \(heard)")
        other.stop()
        try await attach()
        verdicts = []
    }

    /// Up to build 29 a Mac sends busy and hangs up 250 ms later, whatever the
    /// refused viewer asks. test-companion-compat.sh runs that build itself.
    func olderBusyMac(_ other: ViewerCompanion, heard: () -> [HostIdentity.Verdict]) async throws {
        guard let key = MemoryKey.load(account: MemoryKey.viewerAccount(address: Loopback.address)) else {
            throw Failure(description: "no pairing")
        }
        let parameters = Loopback.parameters(key: key)
        let listener = try NWListener(using: parameters, on: .any)
        var refused: [CompanionLink] = []
        listener.newConnectionHandler = { connection in
            MainActor.assumeIsolated {
                let link = CompanionLink(connection)
                refused.append(link)
                link.onReady = {
                    link.send(.issue(.busy))
                    Task { try? await Task.sleep(for: .milliseconds(250)); link.close() }
                }
                link.start()
            }
        }
        listener.start(queue: .main)
        defer { listener.cancel() }
        try await wait("older Mac") { (listener.port ?? .any) != .any }
        let port = Loopback.port
        defer { Loopback.port = port }
        Loopback.port = listener.port
        let before = heard().count
        other.attach(address: Loopback.address, fingerprint: fingerprint)
        try await wait("older busy Mac") { heard().count > before }
        try check(heard().dropFirst(before) == [.unreachable(.busy)], "older busy Mac \(heard())")
        try await wait("quiet retry", timeout: .seconds(9)) { refused.count >= 2 }
        // The first viewer leaves. Nobody presses Try again.
        Loopback.port = port
        viewer.stop()
        try await wait("released link") { host.idle }
        try await wait("free link", timeout: .seconds(12)) { other.ready }
        try check(heard().last == .verified && !heard().contains(.unreachable(.link)), "freed link \(heard())")
        other.stop()
        try await wait("released link") { host.idle }
        try await attach()
    }

    func rawLink() throws -> CompanionLink {
        guard let key = MemoryKey.load(account: MemoryKey.viewerAccount(address: Loopback.address)),
              let port = Loopback.port else { throw Failure(description: "no pairing") }
        return CompanionLink(NWConnection(host: .init(Loopback.address), port: port,
                                          using: Loopback.parameters(key: key)))
    }

    func features() async throws {
        var phone: [Sample?] = []
        viewer.onFeature(SampleFeature.name) { payload in
            phone.append(payload.flatMap { try? JSONDecoder().decode(Sample.self, from: $0) })
        }
        defer { viewer.onFeature(SampleFeature.name, nil) }
        try check(viewer.supports(SampleFeature.name) && !viewer.supports("other") && sample.attaches == 1,
                  "feature advertisement")
        try check(!viewer.send(Sample(value: 1), to: "other"), "sent a feature the host never listed")
        viewer.channel?.send(.feature(name: "other", payload: Data())) // Unknown here, still not fatal.
        try check(viewer.send(Sample(value: 4), to: SampleFeature.name), "feature send refused")
        try await wait("feature round trip") { phone == [Sample(value: 8)] }
        // A repeated attach must not restart it. A pause must end it and mute
        // the reply that belonged to the old attachment.
        viewer.channel?.send(.attach(fingerprint: fingerprint))
        let old = sample.reply
        viewer.pause()
        try await wait("feature detach") { sample.detaches == 1 }
        try check(sample.attaches == 1 && phone == [Sample(value: 8), nil], "feature lifecycle")
        try check(old?.send(Sample(value: 9)) == false && !viewer.send(Sample(value: 5), to: SampleFeature.name),
                  "retired feature could still send")
        viewer.channel?.send(.feature(name: SampleFeature.name, payload: Data("{\"value\":6}".utf8)))
        try await attach()
        // Features attach one message after the status that makes it ready.
        try await wait("features attached again") { sample.attaches == 2 }
        try check(sample.attaches == 2 && sample.received == [Sample(value: 4)], "paused host accepted a feature")
    }

    func copyText() async throws {
        var mac: [String] = []
        var phone: [String] = []
        var sent: [Bool] = []
        var received: [Bool] = []
        host.clipboard.receive = { mac.append($0); return true }
        defer { host.clipboard.receive = nil; viewer.clipboard.receive = nil }

        // Receiving is opt-in. The sender must see a negative receipt.
        host.sendText("declined") { received.append($0) }
        try await wait("declined copy") { received == [false] }

        viewer.clipboard.receive = { phone.append($0); return true }
        let text = "Résumé — 台北 👋\n\tline 2"
        let limit = String(repeating: "a", count: CompanionClipboard.maxBytes)
        viewer.sendText(text) { sent.append($0) }
        host.sendText(limit) { received.append($0) }
        try await wait("clipboard receipts") { sent == [true] && received == [false, true] }
        try check(mac == [text] && phone == [limit], "clipboard content or direction")
        viewer.sendText(limit + "!") { sent.append($0) }
        try check(sent == [true, false], "oversize copy accepted")
        viewer.sendText("in flight") { sent.append($0) }
        viewer.clipboard.cancel()
        try check(sent == [true, false, false], "pending copy retained after cancel")
        viewer.sendText("next") { sent.append($0) }
        try await wait("copy following cancellation") { sent == [true, false, false, true] }
        try check(mac == [text, "in flight", "next"], "copies lost or duplicated")
    }

    func attach() async throws {
        viewer.attach(address: Loopback.address, fingerprint: fingerprint)
        try check(viewer.state == .connecting, "attachment must wait for status")
        try await wait("attached status") { host.connected && viewer.ready && viewer.status == host.status }
        try check(viewer.status.supportsDisplay && viewer.status.supportsMicrophone &&
                  viewer.status.accessibility && !host.hasLease, "attached capabilities")
        if #available(macOS 14.2, *) { try check(viewer.status.supportsQuiet, "quiet capability") }
    }

    func pair() async throws {
        try check(!host.enabled && viewer.state == .unpaired, "clean initial state")
        viewer.attach(address: Loopback.address, fingerprint: fingerprint)
        try check(viewer.state == .unpaired && viewer.channel == nil, "unpaired viewer connected")
        guard let code = host.pairingCode(address: Loopback.address),
              let pair = CompanionKey.parse(code), pair.address == Loopback.address,
              MemoryKey(value: pair.key).save(account: MemoryKey.viewerAccount(address: pair.address))
        else { throw Failure(description: "synthetic pairing failed") }
        viewer.attach(address: Loopback.address, fingerprint: nil)
        try check(viewer.state == .missingCertificate && viewer.channel == nil, "missing leaf accepted")
        host.start(certificateURL: certificate)
        try await wait("ephemeral listener") { host.boundPort != nil }
        Loopback.port = host.boundPort
        try check(host.enabled && host.pairingCode(address: Loopback.address) == nil, "pairing while streaming")
        try await attach()
        let other = ViewerCompanion()
        defer { other.stop() }
        other.attach(address: Loopback.address, fingerprint: fingerprint)
        try await wait("second viewer rejected") { other.state == .busy && other.channel == nil }
        try check(host.connected && viewer.ready, "second viewer displaced the first")
    }

    func actions() async throws {
        let safari = viewer.status.bundleID
        try check(safari == "com.apple.Safari" && viewer.status.appName == "Safari" &&
                  !viewer.status.textFocused, "initial app context")
        viewer.requestCommands()
        try await wait("Safari menu") { viewer.menuPaths == MacCommands.paths }
        let context = viewer.context
        let input = InputManager()
        let runner = ShortcutRunner()
        func run(_ item: ViewerShortcut) {
            runner.run(item, connected: viewer.ready, menu: viewer.context.menu,
                       input: input, runMenu: viewer.runMenu)
        }
        guard let suggestion = context.suggestions.first, let menu = context.menu.last else {
            throw Failure(description: "missing Safari actions")
        }
        run(suggestion)
        try check(input.events == ["down 8 l", "up 8 l"], "Safari address shortcut")
        run(menu)
        viewer.moveWindow(to: nil)
        viewer.moveWindow(to: 37)
        try await wait("ordered moves") { MacCommands.moves.count >= 2 }
        try check(MacCommands.moves == [nil, 37] &&
                  MacCommands.runs == [.menu(MacCommands.paths[1], bundle: safari)], "menu and window targets")

        MacCommands.app.textFocused = true
        try await wait("same-app text focus") { viewer.status.textFocused }
        try check(viewer.menuPaths == MacCommands.paths, "focus update discarded menu")
        MacCommands.app = ("com.apple.dt.Xcode", "Xcode", false)
        MacCommands.trusted = false
        try await wait("app change") { viewer.status.appName == "Xcode" && !viewer.status.accessibility }
        try check(!viewer.status.textFocused && viewer.menuPaths.isEmpty && viewer.context.preset == .xcode,
                  "stale context")
        viewer.moveWindow(to: 99)
        viewer.requestCommands()
        try await wait("new app menu") { viewer.menuPaths == MacCommands.paths }
        run(menu)
        viewer.runMenu(path: MacCommands.paths[1], bundleID: safari)
        viewer.runMenu(path: ["Missing", "Item"], bundleID: viewer.status.bundleID)
        try check(UIAccessibility.announcements.count == 2 && viewer.notice != nil, "invalid menu feedback")
        MacCommands.trusted = true
        try await wait("permission restored") { viewer.status.accessibility }
        viewer.moveWindow(to: 42) // Ordered fence for the rejected calls above.
        try await wait("permitted move") { MacCommands.moves.last == 42 }
        try check(MacCommands.moves == [nil, 37, 42] && MacCommands.runs.count == 1, "stale controls ran")
    }

    func adaptive() async throws {
        viewer.resize(landscape, starting: true)
        try await wait("adaptive begin") { viewer.status.displayID == displays.id && !viewer.resizing }
        try check(displays.sizes.count == 1 && displays.sizes[0] == (1280, 1.6), "initial display geometry")
        viewer.resize(portrait)
        try await wait("adaptive resize acknowledgement") { displays.sizes.count >= 2 && !viewer.resizing }
        try check(displays.sizes.count == 2 && displays.sizes[1] == (960, 0.625) &&
                  viewer.status.displayID == displays.id, "portrait geometry")
        viewer.restoreDisplay()
        try check(viewer.resizing, "restore control not pending")
        try await wait("explicit restore") { viewer.status.displayID == nil && !viewer.resizing }
        try check(!displays.isAdaptive && displays.restores == 1, "explicit workspace restoration")
    }

    func startWorkspace() async throws {
        try await wait("resize cooldown") { host.canResize }
        viewer.resize(landscape, starting: true)
        try await wait("temporary workspace") {
            displays.isAdaptive && viewer.status.displayID == displays.id && !viewer.resizing
        }
    }

    func startAudio() async throws {
        viewer.setListening(true, quiet: viewer.status.supportsQuiet)
        viewer.setMicrophone(true, useAsDefault: true)
        try await wait("duplex audio confirmation") {
            viewer.status.listening && viewer.status.microphone && viewer.status.defaultInput
        }
        try check(viewer.listening && viewer.sharingMicrophone && viewer.device.playing &&
                  viewer.device.emit != nil && host.source.emit != nil && host.sink.active &&
                  host.sink.starts.last == true && viewer.status.quiet == viewer.status.supportsQuiet &&
                  host.source.quiet == viewer.status.quiet && KeyClicks.shared.isMuted, "audio controls")
    }

    func checkSilent() throws {
        for status in [host.status, viewer.status] {
            try check(!status.microphone && !status.defaultInput && !status.listening && !status.quiet,
                      "stale audio status")
        }
        try check(!viewer.listening && !viewer.sharingMicrophone && !viewer.device.playing &&
                  viewer.device.emit == nil && !KeyClicks.shared.isMuted, "viewer still recording or playing")
        try check(!host.sink.active && host.source.emit == nil && !host.source.quiet, "host still routing audio")
    }

    func media() async throws {
        try await startWorkspace()
        try await startAudio()
        let up = [Data([1, 2]), Data([3, 4, 5, 6])]
        let down = [Data([7, 8, 9, 10]), Data([11, 12])]
        for i in up.indices {
            viewer.device.emit?(up[i])
            host.source.emit?(down[i])
        }
        try await wait("both PCM streams") { host.sink.received.count >= 2 && viewer.device.received.count >= 2 }
        try check(host.sink.received == up && viewer.device.received == down, "PCM contents/order")
        host.sink.onDeviceLost?()
        try await wait("microphone device loss") {
            !viewer.sharingMicrophone && !viewer.status.microphone && !viewer.status.supportsMicrophone
        }
        try check(viewer.device.emit == nil && !host.sink.active && !viewer.status.defaultInput &&
                  viewer.listening && KeyClicks.shared.isMuted, "microphone loss affected playback")
        host.source.onInterruption?(nil)
        try await wait("source interruption") { !viewer.listening && !viewer.status.listening }
        try checkSilent()
    }

    func replaceCertificate() throws {
        // Alternate the serial number in the synthetic DER leaf.
        let old = fingerprint
        alternateSerial.toggle()
        try check(!fingerprint.isEmpty && old != fingerprint, "fixture rotation")
        try pem.write(to: certificate, atomically: true, encoding: .utf8)
        host.replacingStream()
        host.start(certificateURL: certificate)
    }

    func restart() async throws {
        // Refresh capabilities after the simulated device loss.
        viewer.pause()
        try await wait("paused host") { !host.connected && host.hasLease }
        try await attach()
        try await startAudio()
        let starts = viewer.device.starts
        let routes = host.sink.starts
        let peer = host.peer
        let oldMic = viewer.device.emit
        let oldSource = host.source.emit
        viewer.resize(portrait)
        viewer.pause()
        try await wait("paused duplex session") { !host.connected && host.hasLease }
        try checkSilent()
        let leased = CompanionStatus(displayID: displays.id)
        try check(viewer.state == .offline && viewer.status == leased && host.status == leased &&
                  viewer.menuPaths.isEmpty && displays.isAdaptive, "pause must retain only the display")
        viewer.setMicrophone(true, useAsDefault: true)
        viewer.moveWindow(to: 100)
        try replaceCertificate()
        try await attach()
        oldMic?(Data([13, 14]))
        oldSource?(Data([15, 16]))
        viewer.moveWindow(to: 43)
        viewer.requestCommands()
        try await wait("reattached menu") { !viewer.menuPaths.isEmpty }
        try checkSilent()
        try check(viewer.device.starts == starts && host.sink.starts == routes &&
                  host.sink.received.count == 2 && viewer.device.received.count == 2, "media resumed on reattach")
        try check(peer != nil && host.peer === peer && viewer.status.displayID == displays.id &&
                  displays.restores == 1 && displays.sizes.count == 3 &&
                  MacCommands.moves == [nil, 37, 42, 43], "restart lost lease or applied paused action")
    }

    func checkCleared(_ state: ViewerCompanion.State) throws {
        try check(viewer.state == state && viewer.channel == nil && viewer.status == CompanionStatus() &&
                  viewer.menuPaths.isEmpty && !viewer.resizing, "viewer context survived disconnect")
        try check(host.idle && !host.hasLease && !displays.isAdaptive && host.status == CompanionStatus(),
                  "host resources survived disconnect")
        try checkSilent()
    }

    func disconnect() async throws {
        try await startAudio()
        viewer.stop()
        try await wait("viewer disconnect restoration") { host.idle }
        try checkCleared(.unpaired)
        try check(displays.restores == 2 && host.boundPort == Loopback.port, "listener or restoration after stop")
        try await attach()
        try checkSilent()
    }

    func leaseExpiry() async throws {
        try await startWorkspace()
        try await startAudio()
        let pausedAt = ContinuousClock.now
        viewer.pause()
        try await wait("lease after pause") { !host.connected && host.hasLease }
        try checkSilent()
        try check(displays.isAdaptive && viewer.status.displayID == displays.id, "premature restoration")
        // Allow the actual 20 s lease and update loop to close an otherwise
        // healthy link. No forced close or synthetic timeout callback.
        try await wait("host lease expiry", timeout: .seconds(25)) { host.idle && viewer.channel == nil }
        try checkCleared(.offline)
        try check(pausedAt.duration(to: .now) >= .seconds(20) && displays.restores == 3,
                  "incorrect lease duration or workspace restoration")
        try await attach()
        try checkSilent()
    }

    func directReplacement() async throws {
        try await startAudio()
        let stale = viewer.status
        try replaceCertificate()
        viewer.attach(address: Loopback.address, fingerprint: fingerprint)
        try check(viewer.state == .connecting && viewer.device.emit == nil && !viewer.device.playing,
                  "direct replacement left local media running")
        viewer.injectStaleStatus(stale)
        try check(!viewer.ready, "accepted a queued status for the previous stream")
        try await wait("replacement stream attached") {
            host.connected && viewer.ready && viewer.status.streamFingerprint == fingerprint
        }
        try checkSilent()
    }

    func terminate() async throws {
        try await startWorkspace()
        try await startAudio()
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
        try await wait("host termination") { host.stopped && viewer.state == .offline }
        try checkCleared(.offline)
        try check(displays.restores == 4, "termination did not restore exactly once")
        try check(remembered == [MemoryKey.viewerAccount(address: Loopback.address)], "verified address forgotten early")
        var forgot = false
        viewer.onForget = { forgot = true }
        viewer.forget()
        try check(forgot && remembered.isEmpty && !viewer.requiresIdentity(Loopback.address), "forget kept the check")
        host.revoke()
        try checkCleared(.unpaired)
        try check(!host.enabled && MemoryDefaults.standard.values.isEmpty &&
                  MemoryKey.load(account: "host") == nil &&
                  MemoryKey.load(account: MemoryKey.viewerAccount(address: Loopback.address)) == nil,
                  "pairing survived forget or revoke")
    }
}
