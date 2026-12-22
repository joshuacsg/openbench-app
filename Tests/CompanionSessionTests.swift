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

    private static var byte: UInt8 = 41
    static var locked = false
    static func generate() -> Self? { byte += 1; return CompanionKey(Data(repeating: byte, count: 32)).map(Self.init) }
    static func viewerAccount(address: String) -> String { "viewer-\(address)" }
    static func load(account: String) -> Self? { accounts[account] }
    static func remove(account: String) -> Bool { !locked && accounts.removeValue(forKey: account) != nil }
    static func presence(account: String) -> KeyPresence {
        locked ? .unavailable : accounts[account] == nil ? .absent : .present
    }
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
    var previousInputRestored: Bool? { starts.last == true ? !active : nil }
    let isDefaultInput = false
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
        DispatchQueue.global().asyncAfter(deadline: .now() + 65) {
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
        try await pair()
        try await features()
        try await copyText()
        try await actions()
        try await adaptive()
        try await media()
        try await stopsOnTheMac()
        try await endTime()
        try await restart()
        try await disconnect()
        try await leaseExpiry()
        try await directReplacement()
        try await terminate()
        try await lostDevice()
    }

    /// Each Stop in the Mac's menu ends one item and reaches the viewer.
    func stopsOnTheMac() async throws {
        // Refresh capabilities after the simulated device loss.
        viewer.pause()
        try await wait("paused host") { !host.connected }
        try await attach()
        try check(displays.isAdaptive, "display from the media test")
        let (sizes, restores) = (displays.sizes, displays.restores)
        try await startAudio()
        var start = ContinuousClock.now
        host.stopAudio()
        try await wait("audio stop") { !viewer.listening && !viewer.status.listening }
        try check(start.duration(to: .now) < .seconds(1) && !viewer.device.playing && host.source.emit == nil &&
                  viewer.notice != nil, "audio still running")
        try check(viewer.sharingMicrophone && host.sink.active && displays.isAdaptive, "audio stop ended something else")

        // Restarting passes through "off" and must survive it.
        viewer.setListening(true, quiet: false)
        viewer.setListening(true, quiet: true)
        try await wait("audio restarted") { viewer.status.listening && viewer.status.quiet }
        try check(viewer.listening && viewer.device.playing, "own restart was taken for a stop")

        start = .now
        host.stopPhoneMicrophone()
        try await wait("microphone stop") { !viewer.sharingMicrophone && !viewer.status.microphone }
        try check(start.duration(to: .now) < .seconds(1) && viewer.device.emit == nil && !host.sink.active &&
                  host.previousInputRestored == true, "microphone still running")
        try check(viewer.listening && displays.isAdaptive, "microphone stop ended something else")

        start = .now
        host.removeTemporaryDisplay()
        try await wait("display removal") { viewer.status.displayID == nil }
        try check(start.duration(to: .now) < .seconds(1) && displays.restores == restores + 1 && viewer.listening,
                  "display removal")
        viewer.setListening(false, quiet: false)
        try await wait("audio off") { !host.status.listening }
        // Hand the next test the display and counts it expects.
        try await startWorkspace()
        (displays.sizes, displays.restores) = (sizes, restores)
    }

    /// The Mac's end time over the real link: nothing before the viewer asks.
    func endTime() async throws {
        let suite = "fastport-session-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let period = SharingPeriod(defaults: defaults) { true }
        await period.choose(30)
        let feature = HostSharingDeadline(period: period)
        host.register(feature)
        period.begin(resuming: false)
        let end = SharingEnd()
        end.connect(to: viewer)
        viewer.pause()
        try await wait("paused host") { !host.connected }
        try await attach()
        try check(viewer.supports(SharingEndMessage.feature), "end time not offered")
        try await Task.sleep(for: .milliseconds(200))
        try check(end.endsAt == nil, "spoke to a viewer that didn't ask, which drops an older one")
        end.watch(viewer)
        try await wait("time left") { end.endsAt != nil }
        try check(abs(end.endsAt!.timeIntervalSinceNow - 1800) < 2 && end.banner == nil, "wrong end time")
        await period.extend()
        try await wait("extension") { abs(end.endsAt!.timeIntervalSinceNow - 3600) < 2 }
        // A viewer can't move the end, whatever it sends.
        viewer.send(SharingEndMessage(remainingMs: 86_400_000), to: SharingEndMessage.feature)
        try await Task.sleep(for: .milliseconds(200))
        try check(abs((period.remaining ?? 0) - 3600) < 3, "the viewer changed the end time")

        // Two seconds left: a warning, then the end, and only then the stop.
        defaults.set(try JSONEncoder().encode(SharingDeadline(after: 2, clock: .system)), forKey: SharingDeadline.key)
        let last = SharingPeriod(defaults: defaults) { true }
        let closing = HostSharingDeadline(period: last)
        var stopped = false
        last.onExpire = { [self] in stopped = true; last.end(); host.stop() }
        let (sizes, restores) = (displays.sizes, displays.restores)
        try await startAudio()
        closing.attached(feature.currentReply!)
        closing.receive(Data("{\"watch\":true}".utf8))
        last.begin(resuming: true)
        try await wait("last warning") { end.banner != nil }
        try await wait("end of sharing") { stopped }
        try check(end.ended && end.endsAt == nil, "the viewer didn't hear why")
        // Everything the pairing gave is off, and nothing listens for more.
        try check(host.stopped && !host.isListening && !displays.isAdaptive, "still sharing after the end")
        try await wait("viewer offline") { viewer.state == .offline }
        try checkSilent()
        try check(end.ended, "the reason disappeared with the link")
        viewer.stop()
        viewer.onFeature(SharingEndMessage.feature, nil)

        // Hand the next test a running host with the display it expects.
        host.start(certificateURL: certificate)
        try await wait("listener") { host.boundPort != nil }
        Loopback.port = host.boundPort
        try await attach()
        try await startWorkspace()
        (displays.sizes, displays.restores) = (sizes, restores)
    }

    func lostDevice() async throws {
        let account = MemoryKey.viewerAccount(address: Loopback.address)
        func start() async throws {
            host.start(certificateURL: certificate)
            try await wait("listener") { host.boundPort != nil }
            Loopback.port = host.boundPort
        }
        guard let code = host.pairingCode(address: Loopback.address), let old = CompanionKey.parse(code),
              MemoryKey(value: old.key).save(account: account) else { throw Failure(description: "pairing") }
        try await start()
        try await attach()
        let busy = ViewerCompanion()
        busy.attach(address: Loopback.address, fingerprint: fingerprint)
        try await wait("busy viewer") { busy.state == .busy }
        busy.stop()
        busy.attach(address: Loopback.address, fingerprint: fingerprint)

        let began = ContinuousClock.now
        host.stop()
        try check(!host.isListening, "listener survived")
        try check(host.revoke() && host.keyPresence == .absent, "key survived")
        try await wait("both links closed") { viewer.state == .offline && busy.channel == nil }
        try check(began.duration(to: .now) < .seconds(1), "links closed late")
        busy.stop()

        func refused(_ count: Int) async throws {
            for attempt in 0..<count {
                let lost = ViewerCompanion()
                lost.attach(address: Loopback.address, fingerprint: fingerprint)
                try await wait("refusal \(attempt)") { lost.state == .offline }
                try check(!host.connected && lost.status == CompanionStatus(), "old key accepted")
                lost.stop()
            }
        }
        viewer.stop()
        try await refused(3)
        guard let next = host.pairingCode(address: Loopback.address), next != code else {
            throw Failure(description: "paired again with the old key")
        }
        try await start()
        try await refused(10)

        // A locked Keychain: access ends now, deletion follows on a later launch.
        MemoryKey.locked = true
        host.stop()
        try check(!host.revoke() && !host.enabled && host.keyPresence == .unavailable, "claimed a deletion")
        try check(!HostCompanion(displays: displays).enabled, "relaunch restored access")
        MemoryKey.locked = false
        try check(host.keyPresence == .present, "fixture")
        let relaunched = HostCompanion(displays: displays)
        try check(!relaunched.enabled && relaunched.keyPresence == .absent && MemoryDefaults.standard.values.isEmpty,
                  "the old key was never deleted")
        _ = MemoryKey.remove(account: account)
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
        viewer.forget()
        host.revoke()
        try checkCleared(.unpaired)
        try check(!host.enabled && MemoryDefaults.standard.values.isEmpty &&
                  MemoryKey.load(account: "host") == nil &&
                  MemoryKey.load(account: MemoryKey.viewerAccount(address: Loopback.address)) == nil,
                  "pairing survived forget or revoke")
    }
}
