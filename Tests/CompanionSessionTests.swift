// Run with Scripts/test-companion-session.sh. Appended to temporary copies of
// HostCompanion and ViewerCompanion. Device state lives entirely in the
// in-memory fakes below. No mock transport or direct receive().
import AppKit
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
    var data: Data { value.data }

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

/// Records what a forgotten pairing asks to delete. The real store is on disk.
@MainActor
final class ViewReferenceStore {
    static let shared = ViewReferenceStore()
    var forgotten: [[String]] = []
    func forget(address: String, name: String) { forgotten.append([address, name]) }
}

@MainActor
final class InputManager {
    var events: [String] = []
    var onUnavailableShortcut: (() -> Void)?
    func canSend(_ key: String, modifiers: UInt16) -> Bool { true }
    func keyDown(_ key: String, modifiers: UInt16) -> Bool { events.append("down \(modifiers) \(key)"); return true }
    func keyUp(_ key: String, modifiers: UInt16) { events.append("up \(modifiers) \(key)") }
    let routeID: UUID? = UUID()
    func tapKey(_ key: String, modifiers: UInt16) -> Bool {
        let sent = keyDown(key, modifiers: modifiers)
        keyUp(key, modifiers: modifiers)
        return sent
    }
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
    var created = 0

    func beginAdaptiveDisplay(longEdge: Int, aspect: Double) throws -> UInt32 {
        sizes.append((longEdge, aspect))
        if !isAdaptive { created += 1 }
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
    var probes = 0
    func probe() -> OSStatus? {
        guard !active else { return nil }
        probes += 1
        return noErr
    }
}

enum MacAudioStop: String, Codable {
    case output, permission, capture
    init(_ error: Error) { self = error as? SourceFailure == .route ? .output : .permission }
}

enum SourceFailure: Error { case route, refused }

@MainActor
final class MacAudioSource {
    var onInterruption: ((Error) -> Void)?
    var emit: ((Data) -> Void)?
    var quiet = false
    var refuses = false
    func start(quiet: Bool, send: @escaping (Data) -> Void) async throws {
        if refuses { throw SourceFailure.refused }
        self.quiet = quiet
        emit = send
    }
    func stop() { emit = nil; quiet = false }
}

@MainActor
final class ViewerAudio {
    var onInterruption: ((AudioStop) -> Void)?
    var emit: ((Data) -> Void)?
    var starts = 0
    var playing = false
    var received: [Data] = []
    var route = AudioRoute([(AudioRoute.builtInSpeaker, "Speaker")])
    var lastRoute = AudioRoute()
    var refusal: ListeningRefusal?
    func startListening(avoidingSpeaker: Bool = false) throws {
        if let refusal { throw refusal }
        playing = true
        lastRoute = route
    }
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
    /// Every packet that really arrived, on its way to the production handler.
    func watch(_ log: @escaping (CompanionMessage) -> Void) {
        let forward = link?.onMessage
        link?.onMessage = { log($0); forward?($0) }
    }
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
    func forgetDisplayChange() { displayChanged = nil }
    var context: ShortcutContext {
        ShortcutContext(bundle: status.bundleID, manual: .general, paths: menuPaths)
    }
}

// End of shared fixtures for Scripts/test-identity-link.sh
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
    var blocks = 0
    func controlBlocked() { blocks += 1 }
    var pairingsEnded = 0
    func pairingEnded() { pairingsEnded += 1 }
}

/// Settings that never reach the disk.
private final class VolatileDefaults: UserDefaults {
    private var values: [String: Bool] = [:]
    override func bool(forKey key: String) -> Bool { values[key] ?? false }
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
}

@MainActor
private final class CheckSurface: RemoteCheckSurface {
    let region = RemoteCheckRegion(window: CGRect(x: 546, y: 331, width: 420, height: 320),
                                   display: CGRect(x: 0, y: 0, width: 1512, height: 982))
    let targetExposed = true
    func place(on displayID: UInt32) -> RemoteCheckRegion? { region }
}

/// Stands in for the Mac's screens. No window exists in this test.
@MainActor
private final class SessionScreens: ScreenCoverSystem {
    let screens = [CoverScreen(id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900)),
                   CoverScreen(id: 71, frame: CGRect(x: 1440, y: 0, width: 1280, height: 800))]
    let canWatchKeys = true
    let keysArrive = true
    var covers: [UInt32] = []
    var press: ((Int64?) -> Void)?
    func isMirrored(_ display: UInt32) -> Bool { false }
    func watch(engine: Int32?, input: @escaping (Int64?) -> Void,
               interrupted: @escaping (ScreenCoverReason) -> Void, tick: @escaping @MainActor () -> Void) -> Bool {
        press = input
        return true
    }
    func stopWatching() { press = nil }
    func cover(_ screen: CoverScreen) -> Bool { covers.append(screen.id); return true }
    func explain(keys: Bool) {}
    func removeCovers() { covers = [] }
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
    let engine = EngineControl(defaults: VolatileDefaults())
    let screens = SessionScreens()
    var coverTime = ContinuousClock.now
    /// On from an earlier pairing, which the first one here must not inherit.
    lazy var coverSwitch = ScreenCoverController(system: screens, allowed: true, now: { [unowned self] in coverTime }, save: { _ in })
    lazy var cover = ScreenCoverFeature(
        cover: coverSwitch, temporary: { 71 }, virtual: { [] }, engine: { nil })
    var macFocus: UInt32?
    var focusReads = 0
    /// In memory. The shared one writes the app's own defaults.
    var remembered: [String] = []
    lazy var verified = VerifiedHosts(load: { [] }, save: { [unowned self] in remembered = $0 })
    var verdicts: [HostIdentity.Verdict] = []
    var asked: [String] = []
    var released: [String] = []
    lazy var lease = InputLeaseHost(input: HeldInput(
        isButtonDown: { _ in true }, isKeyDown: { _ in true },
        releaseButton: { [unowned self] in released.append("button \($0)") },
        releaseKey: { [unowned self] in released.append("key \($0)") }))
    private let checkSurface = CheckSurface()
    private lazy var desk = RemoteCheckDesk(
        readPower: { RemoteCheckPower(onBattery: true, percent: 62, idleSleepMinutes: 10, hasLid: true) })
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
        DispatchQueue.global().asyncAfter(deadline: .now() + 330) {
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
        host.register(lease)
        host.register(HostViewOnly(engine: engine, companion: host))
        host.register(cover)
        try installDriver()
        let setup = MicrophoneSetup(driver: driver, resources: nil, output: host.output, open: { _ in })
        host.register(MicrophoneSetupFeature(setup: setup, interval: .milliseconds(100)) { [host] in host.setMicrophoneAvailable($0) })
        let audioStop = AudioStopFeature()
        host.register(audioStop)
        host.onAudioStop = { audioStop.report(MacAudioStop($0)) }
        host.onStoppedHere = { audioStop.stoppedHere($0) }
        host.register(FocusDisplayFeature(every: .milliseconds(40)) { [weak self] in
            self?.focusReads += 1
            return self?.macFocus
        })
        desk.surface = checkSurface
        host.register(desk)
        try installFiles()
        viewer.verifiedHosts = verified
        viewer.onIdentity = { [unowned self] in verdicts.append($0); asked.append($1) }
        try await pair()
        try await features()
        try await heldInput()
        try await identity()
        try await busyIdentity()
        try await reviewedTyping()
        try await remoteCheck()
        try await remoteCheckInViewOnly()
        try await files()
        try await copyText()
        try await undoCopy()
        try await keyboardLayout()
        try await actions()
        try await adaptive()
        try await viewOnly()
        try await covers()
        try await microphoneSetup()
        try await media()
        try await stopsOnTheMac()
        try await endTime()
        try await power()
        try await restart()
        try await disconnect()
        try await leaseExpiry()
        try await directReplacement()
        try await rotation()
        try await resumeListening()
        try await listeningCard()
        try await focusedDisplay()
        try await workspaceStart()
        try await olderViewer()
        try await terminate()
        try filesRevoked()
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

    /// The Mac's layout over the real link: on attach and on change, also in View
    /// only, and to nobody else.
    func keyboardLayout() async throws {
        func layout(_ name: String, _ top: String) -> MacKeyboardLayout {
            let codes: [UInt16] = [12, 13, 14, 15, 17, 16, 32, 34, 31, 35, 0, 1, 2, 3, 5, 4, 38, 40, 37, 6, 7, 8, 9]
            let keys = zip(codes, top + "sdfghjklmwxcv").map { code, letter in
                let plain = String(letter), shifted = letter.uppercased()
                return MacKeyboardLayout.Key(code: code, plain: plain, shifted: shifted, command: plain,
                                             commandShifted: shifted, control: plain)
            }
            return MacKeyboardLayout(id: name, name: name, inputMethod: false, keys: keys)
        }
        var current = layout("French", "azertyuiop"), changed: (@MainActor () -> Void)?
        host.register(KeyboardLayoutSource(read: { current }, observe: { changed = $0; return { changed = nil } }))
        var phone: [KeyboardLayoutMap?] = [], detached = 0
        viewer.onFeature(MacKeyboardLayout.feature) { payload in
            if let payload { phone.append(KeyboardLayoutMap(payload: payload)) } else { detached += 1 }
        }
        defer { viewer.onFeature(MacKeyboardLayout.feature, nil) }
        viewer.pause()
        try await wait("paused host") { !host.connected }
        try check(changed == nil && phone.isEmpty, "watching without a viewer that knows about it")
        host.blocksControl = true
        try await attach()
        try await wait("first layout") { phone.count == 1 }
        try check(phone[0]?.name == "French" && phone[0]?.chord("a", modifiers: 8)?.key == "q", "wrong first layout")
        current = layout("Swapped", "qwertzuiop")
        changed?()
        changed?()
        try await wait("changed layout") { phone.count == 2 }
        try check(phone[1]?.chord("z", modifiers: 8)?.key == "y", "wrong changed layout")
        host.blocksControl = false
        let before = detached
        viewer.pause()
        try await wait("paused host") { !host.connected }
        try check(changed == nil && phone.count == 2 && detached == before + 1, "still watching after the viewer left")
        try await attach()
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
        // Asking when sharing ends changes nothing, so it also works in View only.
        host.blocksControl = true
        end.watch(viewer)
        try await wait("time left") { end.endsAt != nil }
        host.blocksControl = false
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

    let mac = FakePowerSystem()
    var powerClock = Duration.zero
    var powerActions: HostPowerActions?

    /// B08 over the real link, with a Mac that only counts.
    func power() async throws {
        let (sizes, restores) = (displays.sizes, displays.restores)
        let phone = ViewerPower(patience: .milliseconds(600), sleepLimit: .seconds(3))
        phone.use(viewer)
        var outcomes: [ViewerPower.Outcome] = []
        let watching = phone.$report.sink { if let outcome = $0?.outcome { outcomes.append(outcome) } }
        defer { watching.cancel(); viewer.onFeature(PowerWire.feature, nil); viewer.acceptsInput = { true } }
        var asked = 0
        // The link stays open through every pause below.
        host.watch { if case .feature(PowerWire.feature, _) = $0 { asked += 1 } }

        // A Mac from before this feature is never sent it.
        phone.refresh()
        phone.perform(.lock)
        try await Task.sleep(for: .milliseconds(150))
        try check(asked == 0 && phone.allowed.isEmpty && outcomes.isEmpty && viewer.ready, "sent to an older Mac")

        let suite = "companion-session-\(UUID().uuidString)"
        let defaults = Foundation.UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var limits = PowerRunner.Limits()
        limits.fallingAsleep = .milliseconds(300)
        limits.beforeSleep = .milliseconds(100)
        let runner = PowerRunner(system: mac, limits: limits) { [unowned self] in .now.advanced(by: powerClock) }
        runner.beforeSleep = { [unowned self] in
            host.stopAudio()
            host.stopPhoneMicrophone()
            host.removeTemporaryDisplay()
        }
        let actions = HostPowerActions(runner: runner, defaults: defaults) { _ in true }
        actions.follow(pairing: host.$enabled)
        host.register(actions)
        powerActions = actions
        func again() async throws {
            viewer.pause()
            try await wait("paused host") { !host.connected }
            try await attach()
        }
        try await again()
        try check(viewer.supports(PowerWire.feature), "not advertised")
        phone.refresh()
        try await wait("the Mac's list") { asked == 1 }
        phone.perform(.lock)
        phone.perform(.sleep)
        try await Task.sleep(for: .milliseconds(150))
        try check(asked == 1 && phone.allowed.isEmpty && outcomes.isEmpty, "offered without consent")

        await actions.allow(.lock)
        try await wait("lock offered") { phone.allowed == [.lock] }
        phone.perform(.sleep)
        // These act on the Mac, so a stale picture stops them before they leave,
        // also between the two steps.
        viewer.acceptsInput = { false }
        phone.perform(.lock)
        try check(outcomes == [.stale], "stale picture \(outcomes)")
        try await Task.sleep(for: .milliseconds(100))
        try check(asked == 1 && mac.calls == 0, "sent over a stale picture")
        var gate = [true, false]
        viewer.acceptsInput = { gate.removeFirst() }
        phone.perform(.lock)
        try await wait("late refusal") { !phone.busy }
        try check(outcomes == [.stale, .asking, .stale] && asked == 2 && mac.calls == 0, "ran over a stale picture")
        viewer.acceptsInput = { true }

        outcomes = []
        phone.perform(.lock)
        phone.perform(.lock)
        try await wait("the only answer to a lock") { !phone.busy }
        try check(outcomes == [.asking, .requested] && mac.locks == 1 && asked == 4,
                  "lock \(outcomes), \(mac.locks) calls, \(asked) packets")
        // It says so everywhere, and nothing looks like a locked Mac.
        let unproven = "Lock requested. FastPort can’t confirm that the Mac locked. Check it before you leave."
        try check(phone.report?.message == unproven && phone.banner == unproven && phone.report?.symbol != "lock.fill" &&
                  UIAccessibility.announcements.last == unproven, "claimed a lock")
        phone.perform(.lock)
        try await wait("pace") { !phone.busy }
        try check(outcomes.last == .tooSoon && mac.locks == 1 && asked == 5, "ignored the pace")

        // The link goes before the Mac can answer.
        mac.onLock = { [unowned self] in viewer.pause() }
        mac.obeys = false
        powerClock += .seconds(10)
        phone.perform(.lock)
        try await wait("lost link") { mac.locks == 2 }
        mac.onLock = {}
        try check(outcomes.last == .noAnswer && !phone.busy && phone.allowed.isEmpty, "lost link \(outcomes)")
        try check(phone.hasSection, "the warning went away with the buttons")
        try await Task.sleep(for: .milliseconds(400))
        try await again()
        try await wait("offered again") { phone.allowed == [.lock] }
        try check(mac.locks == 2 && !phone.busy && outcomes.last == .noAnswer, "repeated after a reconnect")

        // Refused by macOS: awake, and an ordinary loss later is not a sleep.
        await actions.allow(.sleep)
        try await wait("sleep offered") { phone.allowed == [.lock, .sleep] }
        powerClock += .seconds(10)
        phone.perform(.sleep)
        try await wait("awake") { !phone.busy }
        try check(outcomes.last == .failed && mac.sleeps == 1 && !phone.streamLost() && !phone.slept, "awake \(outcomes)")

        // The link goes, the stream stays, and nobody says what happened.
        mac.obeys = true
        powerClock += .seconds(10)
        phone.perform(.sleep)
        try await wait("sleep requested") { outcomes.last == .requested }
        viewer.pause()
        try check(phone.hasSection && outcomes.last == .requested, "lost link after sleep \(outcomes)")
        try await wait("no word") { !phone.busy }
        try check(outcomes.last == .noAnswer && !phone.streamLost(), "kept saying requested \(outcomes)")
        try await again()
        try await wait("offered again") { phone.allowed == [.lock, .sleep] }

        // View only has its own words, because trying again can't help.
        viewer.acceptsInput = { [unowned self] in !viewer.viewOnly } // As StreamSession.admitInput() does.
        powerClock += .seconds(10)
        let calls = mac.calls
        engine.viewOnly = true
        try await wait("view only") { viewer.viewOnly }
        let packets = asked
        phone.perform(.lock)
        try check(outcomes.last == .viewOnly && !phone.busy, "view only \(outcomes)")
        // A viewer that ignores the notice gets nothing either.
        viewer.send(PowerWire.Request.ask(id: UUID(), action: .lock), to: PowerWire.feature)
        try await wait("refused by the Mac") { asked == packets + 1 }
        engine.viewOnly = false
        try await wait("view only lifted") { !viewer.viewOnly }
        // Switched on while the first or the second step is on its way.
        for (step, outcome) in [(1, ViewerPower.Outcome.viewOnly), (2, .noAnswer)] {
            var steps = 0
            viewer.acceptsInput = { [unowned self] in
                steps += 1
                if steps == step { engine.viewOnly = true }
                return true
            }
            phone.perform(.lock)
            try await wait("no lock in view only") { !phone.busy }
            try check(steps == step && mac.calls == calls && outcomes.last == outcome, "step \(step) in view only \(outcomes)")
            engine.viewOnly = false
            try await wait("view only lifted") { !viewer.viewOnly }
        }

        // The owner takes back the last consent after the question was asked.
        actions.withdraw(.sleep)
        try await wait("one left") { phone.allowed == [.lock] }
        var last = [true]
        viewer.acceptsInput = { [unowned self] in
            if last.popLast() == true { DispatchQueue.main.async { self.powerActions?.withdraw(.lock) } }
            return true
        }
        phone.perform(.lock)
        try await wait("refused") { !phone.busy && phone.allowed.isEmpty }
        try check(outcomes.last == .refused && phone.hasSection && mac.calls == calls, "refusal hidden \(outcomes)")
        viewer.acceptsInput = { true }
        for action in PowerAction.allCases { await actions.allow(action) }
        try await wait("both offered") { phone.allowed == [.lock, .sleep] }

        try await startWorkspace()
        try await startAudio()
        powerClock += .seconds(10)
        phone.perform(.sleep)
        try await wait("asleep") { mac.sleeps == 3 }
        try check(outcomes.last == .requested && !displays.isAdaptive, "sleep \(outcomes)")
        try checkSilent()
        viewer.pause()
        try check(phone.streamLost() && phone.slept && phone.report == nil, "loss without its reason")
        try check(!phone.streamLost(), "a second loss was called sleep")
        phone.streamStarted()
        try check(!phone.slept && mac.calls == 5, "unexpected calls")

        await actions.allow(.lock)
        try await wait("paused host") { !host.connected }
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
        // Keep an actual second TLS connection open, like a viewer deciding
        // whether to request a handoff. Its .busy packet proves it is already
        // at the Mac when sharing ends.
        let busy = try rawLink()
        defer { busy.close() }
        var refusedAsBusy = false, closed = false
        busy.onMessage = { if $0 == .issue(.busy) { refusedAsBusy = true } }
        busy.onClose = { closed = true }
        busy.start()
        try await wait("busy viewer") { refusedAsBusy }
        try check(!closed, "busy connection closed before Stop")

        guard let powerActions else { throw Failure(description: "power test order") }
        for action in PowerAction.allCases { await powerActions.allow(action) }
        try check(powerActions.consents == [.lock, .sleep], "consents")
        let calls = mac.calls

        let began = ContinuousClock.now
        host.stop()
        try check(!host.isListening, "listener survived")
        try check(host.revoke() && host.keyPresence == .absent, "key survived")
        try check(powerActions.consents.isEmpty, "a lost device kept lock or sleep")
        try await wait("both links closed") { viewer.state == .offline && closed }
        try check(began.duration(to: .now) < .seconds(1), "links closed late")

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
        try check(powerActions.paired && powerActions.consents.isEmpty && mac.calls == calls, "a new pairing inherited consent")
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

    func heldInput() async throws {
        try check(viewer.supports(InputLease.feature), "lease advertisement")
        var held = InputLease(buttons: [0], keys: ["Shift"])
        let sender = InputLeaseSender()
        sender.start(held: { held }, send: { [viewer] in viewer.send($0, to: InputLease.feature) })
        defer { sender.stop() }
        // Longer than a lease lives, so renewals must be arriving.
        try await Task.sleep(for: .milliseconds(2_500))
        try check(released.isEmpty, "released a renewed lease")
        viewer.pause()
        try await wait("release after the viewer left") { released == ["button 0", "key 56"] }
        held = InputLease()
        try await attach()

        // A frozen picture also stops what bypasses the stream.
        let runs = MacCommands.runs.count, moves = MacCommands.moves.count
        var copied: [Bool] = []
        viewer.acceptsInput = { false }
        defer { viewer.acceptsInput = { true } }
        viewer.runMenu(path: MacCommands.paths[0], bundleID: MacCommands.app.bundleID)
        viewer.moveWindow(to: 1)
        viewer.sendText("frozen") { copied.append($0) }
        try await Task.sleep(for: .milliseconds(300))
        try check(copied == [false] && MacCommands.runs.count == runs && MacCommands.moves.count == moves,
                  "acted on the Mac during a hold")
        try check(released.count == 2, "released twice")
    }

    func reviewedTyping() async throws {
        let reviewed = ViewerReviewedInput(patience: .seconds(4))
        reviewed.use(viewer)
        defer { reviewed.sessionEnded(); viewer.onFeature(ReviewedInput.feature, nil) }
        var states: [PendingSubmission.State] = []

        // An older host never lists it, so it must never see a packet for it.
        var packets = 0
        let deliver = host.peer?.onMessage
        host.peer?.onMessage = {
            if case .feature(ReviewedInput.feature, _) = $0 { packets += 1 }
            deliver?($0)
        }
        reviewed.findTarget(accept: true)
        reviewed.send("too early", returnKey: true) { states.append($0) }
        viewer.moveWindow(to: 7) // Ordered fence.
        try await wait("fence") { MacCommands.moves == [7] }
        try check(!reviewed.supported && reviewed.path == .unchecked && packets == 0 && reviewed.destination == .none && states.isEmpty &&
                  reviewed.pending.item == nil,
                  "older host received reviewed input: \(packets) \(reviewed.path) \(reviewed.destination) \(states)")
        MacCommands.moves = []
        host.peer?.onMessage = deliver

        var runs = 0, chunks: [String] = [], returns = 0
        var focus = "field", onPost: (() -> Void)?, onReturn: (() -> Void)?
        let typer = ReviewedTyper<String>(check: { focus == $0 ? nil : .changed }, post: { chunk, _ in
            if chunks.isEmpty { runs += 1 }
            chunks.append(chunk)
            onPost?()
            return true
        }, pressReturn: { _ in returns += 1; onReturn?(); return true }, pause: { [self] _ in
            // Hold the next chunk until the host has seen the cut.
            while viewer.channel == nil, host.connected { try? await Task.sleep(for: .milliseconds(2)) }
            await Task.yield()
        })
        host.register(ReviewedInputFeature<String>(typer: typer) { .success((focus, "TextEdit", "Notes.txt")) })
        viewer.pause()
        try await wait("pause before the new feature") { !host.connected }
        try await attach()

        func target() async throws {
            reviewed.findTarget(accept: true)
            try await wait("bound target") { if case .bound = reviewed.destination { true } else { false } }
            chunks = []; returns = 0; runs = 0; states = []
        }
        let draft = String(repeating: "0123456789", count: 9)
        try await target()
        try check(reviewed.path == .checked, "supported path")
        guard case .bound(let bound) = reviewed.destination, bound.label == "TextEdit: Notes.txt" else {
            throw Failure(description: "target label")
        }
        // Over a stale picture nothing leaves, and the draft keeps its target.
        viewer.acceptsInput = { false }
        try check(!reviewed.send(draft, returnKey: true) { states.append($0) }, "typed over a stale picture")
        try await Task.sleep(for: .milliseconds(150))
        try check(states.isEmpty && chunks.isEmpty && !reviewed.sending && reviewed.pending.item == nil &&
                  reviewed.destination == .bound(bound), "a refused draft lost its target")
        viewer.acceptsInput = { true }
        reviewed.send(draft, returnKey: true) { states.append($0) }
        try await wait("typed draft") { states.count == 1 }
        let complete = ReviewedInput.Result(outcome: .typedWithReturn, typed: 90, total: 90)
        try check(states == [.known(complete)] && chunks.joined() == draft && returns == 1, "typed text")

        try await target()
        focus = "other"
        reviewed.send(draft, returnKey: true) { states.append($0) }
        try await wait("refused draft") { states.count == 1 }
        try check(states == [.known(.init(outcome: .refused(.changed), typed: 0, total: 90))] && chunks.isEmpty &&
                  returns == 0 && reviewed.pending.item?.text == draft, "changed target")
        reviewed.findTarget(accept: false)
        try await wait("proposed target") { if case .proposed = reviewed.destination { true } else { false } }
        reviewed.send(draft, returnKey: true) { states.append($0) }
        try check(states.count == 1 && !reviewed.sending, "typed into a target nobody accepted")

        // Cut while typing, after the last event, and before the Mac hears of it.
        try await target()
        onPost = { [self] in if chunks.count == 2 { viewer.channel?.close() } }
        reviewed.send(draft, returnKey: true) { states.append($0) }
        try await wait("cut while typing") { !states.isEmpty }
        try check(states == [.unknown] && reviewed.pending.item?.text == draft, "interrupted state")
        // The older path must not open up just because the paired link dropped.
        try check([.lost, .waiting].contains(reviewed.path), "lost link offered an unchecked send")
        try await wait("recovered partial result") {
            guard case .known(let result) = reviewed.pending.item?.state else { return false }
            return result.outcome == .stopped && result.typed == chunks.joined().count && result.typed < 90
        }
        try check(runs == 1 && returns == 0, "Return or repeat after a cut")
        onPost = nil

        try await target()
        onReturn = { [self] in viewer.channel?.close() }
        reviewed.send(draft, returnKey: true) { states.append($0) }
        try await wait("recovered complete result") { reviewed.pending.item?.state == .known(complete) }
        try check(states == [.unknown] && runs == 1 && returns == 1 && chunks.joined() == draft, "typed twice")
        onReturn = nil

        // The link returns while View only is on. The question about the draft
        // is answered, and nothing else gets through.
        try await target()
        onReturn = { [self] in engine.viewOnly = true; viewer.channel?.close() }
        reviewed.send(draft, returnKey: true) { states.append($0) }
        try await wait("answer while blocked") { viewer.viewOnly && reviewed.pending.item?.state == .known(complete) }
        try check(states == [.unknown] && runs == 1 && returns == 1, "typed twice")
        onReturn = nil
        chunks = []; returns = 0
        guard let typing = host.feature(ReviewedInputFeature<String>.self) else { throw Failure(description: "no reviewed input") }
        let bind = try JSONEncoder().encode(ReviewedInput.Request.bind(id: UUID()))
        let send = try JSONEncoder().encode(ReviewedInput.Request.send(id: UUID(), token: UUID(), binding: 1, text: "x", returnKey: true))
        let query = try JSONEncoder().encode(ReviewedInput.Request.query(id: UUID(), binding: 1))
        try check(!typing.worksInViewOnly(bind) && !typing.worksInViewOnly(send) && !typing.worksInViewOnly(Data("{}".utf8)) &&
                  typing.worksInViewOnly(query), "wrong messages pass")
        reviewed.findTarget(accept: true)
        try await Task.sleep(for: .milliseconds(300))
        try check(reviewed.destination == .checking && chunks.isEmpty && returns == 0, "bound a target in View only")
        reviewed.dropTarget()
        engine.viewOnly = false
        try await wait("typing allowed again") { !viewer.viewOnly }

        try await target()
        host.peer?.close()
        reviewed.send(draft, returnKey: true) { states.append($0) }
        try await wait("no record") { reviewed.pending.item?.state == .notReceived }
        try check(states == [.unknown] && chunks.isEmpty && returns == 0, "lost request")

        // Another viewer's drafts push out the record during the cut.
        guard let feature = host.feature(ReviewedInputFeature<String>.self) else {
            throw Failure(description: "no reviewed input")
        }
        try await target()
        onReturn = { [self] in viewer.channel?.close() }
        reviewed.send(draft, returnKey: true) { states.append($0) }
        try await wait("cut before eviction") { states == [.unknown] && !host.connected && returns == 1 }
        onReturn = nil
        var others = 0
        feature.attached { reply in
            switch reply {
            case .target(_, _, let token?, _, _, _, let binding):
                feature.receive(.send(id: UUID(), token: token, binding: binding, text: "other", returnKey: false))
            case .result: others += 1
            default: break
            }
        }
        for count in 1...8 {
            feature.receive(.bind(id: UUID()))
            try await wait("draft from another viewer") { others == count }
        }
        feature.detached()
        var answers = 0
        try await wait("reattached after eviction") { viewer.ready }
        reviewed.findTarget(accept: false) { _ in answers += 1 } // Ordered after the question.
        try await wait("answers after eviction") { answers == 1 }
        try check(reviewed.pending.item?.state == .unknown && reviewed.pending.item?.text == draft && returns == 1,
                  "an evicted draft was reported as \(String(describing: reviewed.pending.item?.state))")

        // The phone notices the loss first. The Mac still holds the old link, so
        // it calls its own returning viewer busy, and later lets go.
        try await target()
        let peer = host.peer, release = peer?.onClose
        peer?.onClose = nil
        onReturn = { [self] in viewer.channel?.close() }
        reviewed.send(draft, returnKey: true) { states.append($0) }
        try await wait("cut that only the viewer saw") { states == [.unknown] && returns == 1 }
        onReturn = nil
        try await wait("busy with its own old link") { viewer.state == .busy && viewer.channel == nil }
        try check(host.peer === peer && reviewed.path == .lost && reviewed.pending.unresolved, "held link")
        release?()
        try await wait("recovery after busy", timeout: .seconds(6)) { reviewed.pending.item?.state == .known(complete) }
        try check(viewer.ready && reviewed.path == .checked && runs == 1 && returns == 1, "recovered by typing again")
        // It keeps going after the four quick tries, but only while it has to.
        try check((0...5).map { ViewerCompanion.retryDelay(after: $0, persistent: true) } == [1, 2, 4, 8, 8, 8] &&
                  (3...4).map { ViewerCompanion.retryDelay(after: $0, persistent: false) } == [8, nil] &&
                  viewer.keepsRetrying(), "retry schedule")
        reviewed.sessionEnded()
        try check(reviewed.pending.item == nil && reviewed.destination == .none && !viewer.keepsRetrying(),
                  "draft outlived the session")
        try await wait("settled") { host.connected && viewer.ready }
    }

    /// The phone's model and the Mac's desk over the real paired link.
    func remoteCheck() async throws {
        let suite = "remote-check-session-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RemoteCheckStore(defaults: defaults)
        let loopback = ConnectionRoute(kind: .loopback, address: Loopback.address)
        var video = RemoteCheckModel.Video(connected: true, ready: true, route: loopback)
        let model = RemoteCheckModel(companion: viewer, mac: "Test Mac", store: store) { video }
        model.displayID = 1
        model.open()
        defer { model.close(); desk.windowClosed() }

        try check(model.availability == .windowClosed, "check offered without the test window")
        model.start()
        try check(model.run == nil && !model.permits(.tap), "check started without the test window")
        desk.windowOpened()
        try await wait("open window") { model.window == desk.window }

        func tap(_ point: CGPoint = RemoteCheckLayout.targetCentre) { model.tap(point, in: RemoteCheckLayout.size) }

        func reach(_ step: RemoteCheckStep) async throws {
            model.start()
            guard step != .companion else { return }
            try await wait("code prompt") { if case .code = model.prompt { true } else { false } }
            guard step != .picture else { return }
            guard case .code(let code) = desk.display, case .code(let options, 1) = model.prompt else {
                throw Failure(description: "code not shown")
            }
            try check(options.contains(code) && options.count == 6 && model.region?.valid == true, "code options")
            try check(!model.permits(.tap) && !model.permits(.word), "answer allowed before it was asked for")
            tap()
            model.choose(code)
            try await wait("tap armed") { model.prompt == .tap }
            try check(model.permits(.tap) && desk.display == .target, "tap not permitted")
            guard step != .tap else { return }
            tap()
            tap() // A second touch before the Mac has answered.
            try await wait("word armed") { if case .word = model.prompt { true } else { false } }
            try check(model.permits(.word) && !model.permits(.tap), "word not permitted")
        }

        try await reach(.word)
        guard case .word(let word, 1) = model.prompt, desk.display == .word(word) else { throw Failure(description: "word differs") }
        try await secondViewer(beside: word)
        model.type(word)
        try await wait("passed check") { model.result?.outcome == .passed }
        try check(model.run?.passed == true && model.result?.route == loopback && model.power?.percent == 62, "loopback result")
        try check(model.rows.first { $0.kind == .loopback }?.result?.outcome == .passed &&
                  model.rows.filter { $0.kind == .vpn }.count == 2 &&
                  model.rows.filter { $0.kind == .vpn }.allSatisfy { $0.result == nil }, "loopback pass filled a VPN row")

        // Lose the connection or the paired link before each step.
        video.connected = false
        model.start()
        try check(!model.running && !(model.run?.outcome(.connection) == .passed && model.run?.finished == false), "ran without a connection")
        video.connected = true
        for step in RemoteCheckStep.allCases.dropFirst() {
            if step == .companion { viewer.pause() }
            try await reach(step)
            if step != .companion {
                try check(model.run?.current == step, "\(step) not in progress")
                viewer.pause()
            }
            if step != .companion { try await wait("lost link") { model.run?.finished == true } }
            try check(model.run?.finished == true && model.run?.outcome(step) == .failed && model.run?.repair == .port &&
                      model.result?.outcome == .failed && !model.permits(.tap) && !model.permits(.word), "\(step) after a lost link")
            try await wait("idle Mac") { desk.display == .waiting }
            try await attach()
            try await wait("reopened window") { model.window != nil }
        }

        // A route change while the word is due can't end as a pass, and neither can a lost picture.
        let vpn = ConnectionRoute(kind: .vpn, underlay: .wifi, address: "100.101.4.9")
        video.route = vpn
        try await reach(.word)
        video.route = vpn.over(.cellular)
        video.route?.underlay = .cellular
        try check(!model.permits(.word), "word permitted on another route")
        model.videoChanged()
        try await wait("route change") { model.run?.finished == true }
        try check(model.run?.outcome(.word) == .failed && model.run?.repair == .vpn &&
                  store.results.first?.outcome == .failed, "route change stored a pass")
        video.route = vpn
        try await reach(.picture)
        video.connected = false
        model.videoChanged()
        try check(model.run?.reason == .connectionLost && model.run?.outcome(.picture) == .failed &&
                  model.run?.outcome(.tap) == .notChecked, "lost video")
        video.connected = true

        // Leaving discards the check, and closing the window ends it.
        let saved = store.results
        try await reach(.tap)
        model.cancel()
        try check(model.run == nil && store.results == saved, "unfinished check was stored")
        try await wait("cancelled desk") { desk.display == .waiting }

        // In the background the viewer stops the link while the video still counts as connected.
        try await reach(.tap)
        viewer.stop()
        try check(!model.permits(.tap), "tap permitted without a link")
        try await wait("discarded check") { model.run == nil }
        try check(model.result == nil && store.results == saved, "backgrounding was stored as a failure")
        try await attach()
        try await wait("window after the background") { model.window != nil }
        try await reach(.tap)
        desk.windowClosed()
        try await wait("closed window") { model.run?.finished == true }
        try check(model.run?.reason == .windowClosed && model.availability == .windowClosed && model.run?.repair == .reopen, "closed window")
    }

    /// The check sends the Mac no input, so View only must not stop it or blame
    /// the network.
    func remoteCheckInViewOnly() async throws {
        let suite = "remote-check-view-only-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let video = RemoteCheckModel.Video(connected: true, ready: true,
                                           route: ConnectionRoute(kind: .loopback, address: Loopback.address))
        engine.viewOnly = true
        defer { engine.viewOnly = false }
        try await wait("blocked") { viewer.viewOnly }
        desk.windowOpened()
        defer { desk.windowClosed() }
        let model = RemoteCheckModel(companion: viewer, mac: "Test Mac", store: RemoteCheckStore(defaults: defaults)) { video }
        model.displayID = 1
        model.open() // Asks, because the window was open first.
        defer { model.close() }
        try await wait("window while blocked") { model.window == desk.window }
        model.start()
        try await wait("code while blocked") { if case .code = model.prompt { true } else { false } }
        guard case .code(let code) = desk.display else { throw Failure(description: "code not shown") }
        // Turning it on in the middle changes nothing either.
        engine.viewOnly = false
        try await wait("allowed") { !viewer.viewOnly }
        engine.viewOnly = true
        try await wait("blocked again") { viewer.viewOnly }
        model.choose(code)
        try await wait("tap while blocked") { model.prompt == .tap }
        model.tap(RemoteCheckLayout.targetCentre, in: RemoteCheckLayout.size)
        try await wait("word while blocked") { if case .word = model.prompt { true } else { false } }
        guard case .word(let word, 1) = model.prompt else { return }
        model.type(word)
        try await wait("passed while blocked") { model.result?.outcome == .passed }
        engine.viewOnly = false
        try await wait("allowed again") { !viewer.viewOnly }
    }

    /// Someone else with the same key, during Word. The host keeps one link, so
    /// neither the real app nor hand-made packets reach the first check.
    func secondViewer(beside word: String) async throws {
        let before = desk.display
        let other = ViewerCompanion()
        defer { other.stop() }
        other.attach(address: Loopback.address, fingerprint: fingerprint)
        try await wait("second viewer rejected") { other.state == .busy }
        let run = UUID()
        try check(!other.send(RemoteCheckRequest.begin(run: run, window: desk.window!, displayID: 1), to: RemoteCheck.feature),
                  "second viewer could send a test packet")
        guard let key = MemoryKey.generate() else { throw Failure(description: "no key") }
        let raw = CompanionLink(NWConnection(host: .init(Loopback.address), port: Loopback.port, using: Loopback.parameters(key: key)))
        var closed = false
        raw.onReady = {
            raw.send(.attach(fingerprint: self.fingerprint))
            for request in [RemoteCheckRequest.begin(run: run, window: self.desk.window!, displayID: 1), .cancel(run: run),
                            .answer(RemoteCheckTicket(run: run, number: 1), .word(word))] {
                raw.send(.feature(name: RemoteCheck.feature, payload: try! JSONEncoder().encode(request)))
            }
        }
        raw.onClose = { closed = true }
        raw.start()
        try await wait("second link closed") { closed }
        try check(desk.display == before && viewer.ready && host.connected, "second viewer changed the first check")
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

    /// The real bridge and undo on a private, uniquely named pasteboard.
    func undoCopy() async throws {
        let suite = "companion-session-\(UUID().uuidString)"
        let defaults = Foundation.UserDefaults(suiteName: suite)!
        let board = NSPasteboard.withUniqueName()
        defer { defaults.removePersistentDomain(forName: suite); board.releaseGlobally() }
        func copy(_ text: String) { board.clearContents(); board.setString(text, forType: .string) }
        var text: String? { board.string(forType: .string) }
        let undo = ClipboardUndo(board: ClipboardBoard(board), defaults: defaults)
        host.register(undo)
        undo.setEnabled(true)
        let bridge = MacClipboardBridge(companion: host, board: board)
        try check(bridge.undo === undo, "bridge without undo")
        let phone = ViewerClipboardUndo()
        phone.use(viewer)
        var received: [String] = []
        viewer.clipboard.receive = { received.append($0); return true }
        defer {
            viewer.onFeature(ClipboardUndoWire.feature, nil)
            host.clipboard.receive = nil
            viewer.clipboard.receive = nil
        }
        viewer.pause()
        try await wait("pause before undo") { !host.connected }
        try await attach()

        copy("private Mac text")
        bridge.setSharing(true)
        viewer.sendText("from the phone") { _ in }
        try await wait("undo offer") { phone.offer != nil }
        try check(text == "from the phone", "copy")
        viewer.acceptsInput = { false }
        phone.undo()
        try check(phone.offer != nil, "undo over a stale picture")
        viewer.acceptsInput = { true }
        phone.undo()
        try await wait("undo result") { viewer.notice == ClipboardUndoWire.Outcome.restored.message }
        try check(text == "private Mac text" && phone.offer == nil && undo.offeredUntil == nil, "restore")
        // Sharing polls every 500 ms. Neither the phone's text nor the restored
        // text may come back, while a real copy still does.
        try await Task.sleep(for: .milliseconds(1_300))
        try check(received.isEmpty, "sharing sent the restored text")
        copy("shared on purpose")
        try await wait("shared copy") { received == ["shared on purpose"] }

        viewer.sendText("again") { _ in }
        try await wait("second offer") { phone.offer != nil }
        copy("newer")
        phone.undo()
        try await wait("newer copy") { viewer.notice == ClipboardUndoWire.Outcome.newerCopy.message }
        try check(text == "newer", "overwrote a newer copy")

        viewer.sendText("last") { _ in }
        try await wait("third offer") { phone.offer != nil }
        viewer.pause()
        try check(phone.offer == nil && undo.offeredUntil != nil, "detached offer")
        try await wait("paused undo") { !host.connected }
        try await attach()
        undo.setEnabled(false)
        UIAccessibility.announcements = []
        viewer.notice = nil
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
        try check(sample.pairingsEnded == 1 && !coverSwitch.allowed, "a new pairing inherited an earlier permission")
        coverSwitch.allowed = true
        try check(host.pairingCode(address: Loopback.address) == code && sample.pairingsEnded == 1 && coverSwitch.allowed,
                  "showing the code again withdrew a permission")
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
        viewer.resizeNow(landscape, starting: true)
        try await wait("adaptive begin") { viewer.status.displayID == displays.id && !viewer.resizing }
        try check(displays.sizes.count == 1 && displays.sizes[0] == (1280, 1.6), "initial display geometry")
        viewer.viewportChanged(portrait, automatic: true)
        try await wait("adaptive resize acknowledgement") { displays.sizes.count >= 2 && !viewer.resizing }
        try check(displays.sizes.count == 2 && displays.sizes[1] == (960, 0.625) &&
                  viewer.status.displayID == displays.id, "portrait geometry")
        viewer.restoreDisplay()
        try check(viewer.resizing, "restore control not pending")
        try await wait("explicit restore") { viewer.status.displayID == nil && !viewer.resizing }
        try check(!displays.isAdaptive && displays.restores == 1, "explicit workspace restoration")
    }

    /// Every paired action that could change the Mac, sent by a viewer that
    /// ignores the notice.
    func viewOnly() async throws {
        var copies: [String] = []
        var receipts: [Bool] = []
        host.clipboard.receive = { copies.append($0); return true }
        defer { host.clipboard.receive = nil }
        let before = (runs: MacCommands.runs.count, moves: MacCommands.moves.count, sizes: displays.sizes.count,
                      restores: displays.restores, mic: host.sink.starts.count, features: sample.received.count,
                      pcm: host.sink.received.count)
        func untouched() -> Bool {
            MacCommands.runs.count == before.runs && MacCommands.moves.count == before.moves &&
                displays.sizes.count == before.sizes && !displays.isAdaptive &&
                host.sink.starts.count == before.mic && !host.sink.active && copies.isEmpty &&
                sample.received.count == before.features && host.sink.received.count == before.pcm
        }

        let blocks = sample.blocks
        host.blocksControl = true
        host.blocksControl = true // Said again when the engine starts.
        try check(sample.blocks == blocks + 1, "a running feature was not told to stop")
        try await wait("resize cooldown") { host.canResize }
        viewer.channel?.send(.runMenu(bundleID: host.status.bundleID, path: MacCommands.paths[0]))
        viewer.channel?.send(.moveWindow(displayID: 7))
        viewer.channel?.send(.moveWindow(displayID: nil))
        viewer.channel?.send(.resize(longEdge: 1280, aspect: 1.6))
        viewer.channel?.send(.microphone(enabled: true, useAsDefault: true))
        viewer.channel?.send(.pcm(Data([1, 2])))
        viewer.channel?.send(.feature(name: SampleFeature.name, payload: Data("{\"value\":6}".utf8)))
        viewer.sendText("blocked") { receipts.append($0) } // Also the fence for everything above.
        try await wait("refused copy") { receipts == [false] }
        try check(untouched(), "a blocked action reached the Mac")
        try check(host.connected && viewer.ready && viewer.notice != nil, "refusals must keep the link and say so")
        // Listening doesn't change the Mac.
        viewer.setListening(true, quiet: false)
        try await wait("listening while blocked") { viewer.status.listening }
        viewer.setListening(false, quiet: false)
        try await wait("listening stopped") { !viewer.status.listening }

        // Lifted: nothing is replayed, and the same actions work again.
        host.blocksControl = false
        try await Task.sleep(for: .milliseconds(100))
        try check(untouched(), "a refused action was replayed")
        viewer.sendText("allowed") { receipts.append($0) }
        viewer.moveWindow(to: 42)
        try await wait("allowed again") { receipts == [false, true] && MacCommands.moves.count == before.moves + 1 }
        MacCommands.moves.removeLast() // Later checks count these.
        viewer.setMicrophone(true, useAsDefault: false)
        try await wait("microphone") { host.sink.active && viewer.status.microphone }
        host.blocksControl = true
        try await wait("microphone stopped by the switch") { !host.sink.active && !viewer.status.microphone }
        host.blocksControl = false
        viewer.stopMedia()
        try check(displays.restores == before.restores, "display changed")

        // A viewer that attaches while input is blocked still gets the notice.
        viewer.pause()
        try await wait("pause before the switch") { !host.connected }
        engine.viewOnly = true
        try check(host.blocksControl && !viewer.viewOnly, "the switch did not reach the companion")
        let attaches = sample.attaches
        try await attach()
        try await wait("notice on attaching while blocked") { viewer.viewOnly }
        try check(sample.attaches == attaches + 1, "features did not attach while blocked")
        try check(viewer.send(Sample(value: 7), to: SampleFeature.name), "feature send refused")
        viewer.sendText("still blocked") { receipts.append($0) } // The fence again.
        try await wait("refused copy") { receipts == [false, true, false] }
        try check(sample.received.count == before.features, "a blocked feature ran")
        try check(!viewer.resizeNow(portrait, starting: true), "offered a resize the Mac refuses")
        engine.viewOnly = false
        try await wait("notice lifted") { !viewer.viewOnly && !host.blocksControl }
    }

    func darken() async throws {
        try await wait("cover capability") { viewer.screenCover.state?.ready == true }
        viewer.screenCover.setDark(true)
        try await wait("covers") { viewer.screenCover.state?.dark == true && !viewer.screenCover.pending }
        try check(screens.covers == [1], "wrong screen covered")
    }

    func covers() async throws {
        try await wait("cover state") { viewer.screenCover.state != nil }
        viewer.screenCover.setDark(true)
        try await wait("refusal") { viewer.screenCover.state?.reason == "notShowing" }
        try check(screens.covers.isEmpty && viewer.screenCover.state?.dark == false, "covered before the picture moved")
        cover.engineOutput("INFO viewer{id=4}: stream: encoder starting display_id=Some(71) fps=30\n")
        try await darken()

        screens.press?(0) // Someone at the Mac.
        try check(screens.covers.isEmpty, "local exit waited for the viewer")
        try await wait("local exit notice") { viewer.screenCover.state?.reason == "local" }
        viewer.screenCover.setDark(true)
        try await wait("waiting time") { viewer.screenCover.state?.reason == "wait" }
        coverTime += .seconds(31)
        try await darken()

        // Darkening is an action. Taking the covers off is always allowed.
        viewer.acceptsInput = { false }
        viewer.screenCover.setDark(false)
        try await wait("covers off without input") { viewer.screenCover.state?.dark == false && screens.covers.isEmpty }
        viewer.screenCover.setDark(true)
        try await Task.sleep(for: .milliseconds(200))
        try check(screens.covers.isEmpty && !viewer.screenCover.pending, "darkened for a viewer that may not act")
        viewer.acceptsInput = { true }
        try await darken()

        // View only takes them off, because the viewer could no longer ask.
        engine.viewOnly = true
        try check(screens.covers.isEmpty, "covers stayed on while input is blocked")
        try await wait("blocked notice") { viewer.viewOnly && viewer.screenCover.state?.dark == false }
        engine.viewOnly = false
        try await wait("notice lifted after covers") { !viewer.viewOnly }
        try await darken()

        viewer.pause()
        try await wait("covers after pause", timeout: .milliseconds(500)) { screens.covers.isEmpty }
        try check(viewer.screenCover.state == nil, "viewer still claims dark screens")
        try await attach()
        try await darken()
        viewer.stop()
        try await wait("covers after disconnect", timeout: .milliseconds(500)) { screens.covers.isEmpty }
        try await wait("viewer disconnect") { host.idle }
        try await silentPeer()
        try await attach()
        try check(screens.covers.isEmpty, "covers returned by themselves")
    }

    /// A phone that vanishes without closing its connection. No forced close:
    /// the host has to notice the missing heartbeats itself.
    func silentPeer() async throws {
        guard let key = MemoryKey.load(account: MemoryKey.viewerAccount(address: Loopback.address)) else {
            throw Failure(description: "no pairing")
        }
        let peer = NWConnection(host: .init(Loopback.address), port: Loopback.port, using: Loopback.parameters(key: key))
        defer { peer.cancel() }
        peer.start(queue: .main)
        try await wait("silent peer") { peer.state == .ready }
        let request = try JSONEncoder().encode(ScreenCoverRequest(dark: true))
        for message in [CompanionMessage.attach(fingerprint: fingerprint),
                        .feature(name: CompanionMessage.featureHello, payload: Data()),
                        .feature(name: ScreenCoverMessage.name, payload: request)] {
            peer.send(content: message.frame(), completion: .idempotent)
        }
        try await wait("covers for the silent peer") { screens.covers == [1] }
        let last = ContinuousClock.now
        try await wait("missing heartbeats", timeout: .seconds(12)) { screens.covers.isEmpty }
        try check(last.duration(to: .now) > .seconds(7), "restored for another reason")
        try await wait("silent peer removed") { host.idle }
    }

    var driver: URL { certificate.deletingLastPathComponent().appendingPathComponent("FastPortMicrophone.driver") }

    func installDriver() throws {
        let contents = driver.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": "1.0"], format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
    }

    func microphoneSetup() async throws {
        let before = (sink: host.sink.starts.count, received: host.sink.received.count, viewer: viewer.device.starts)
        try await wait("driver state") { viewer.microphoneSetup.state == .untested && viewer.status.supportsMicrophone }
        try FileManager.default.removeItem(at: driver)
        try await wait("missing driver") { viewer.microphoneSetup.state == .missing && !viewer.status.supportsMicrophone }
        try installDriver()
        try await wait("driver is back") { viewer.microphoneSetup.state == .untested && viewer.status.supportsMicrophone }
        try check(host.sink.starts.count == before.sink && host.sink.received.count == before.received &&
                  viewer.device.starts == before.viewer && !host.sink.active &&
                  !viewer.sharingMicrophone && !viewer.status.microphone, "a driver change started the microphone")
    }

    func startWorkspace() async throws {
        try await wait("resize cooldown") { host.canResize }
        viewer.resizeNow(landscape, starting: true)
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
        try check(AudioDesk.shared.active == [.listening, .microphone], "audio in use without a claim")
        let probes = host.sink.probes
        host.feature(MicrophoneSetupFeature.self)?.setup.test()
        try check(host.sink.probes == probes && host.sink.active, "tested the driver over the viewer's session")
    }

    func checkSilent() throws {
        for status in [host.status, viewer.status] {
            try check(!status.microphone && !status.defaultInput && !status.listening && !status.quiet,
                      "stale audio status")
        }
        try check(!viewer.listening && !viewer.sharingMicrophone && !viewer.device.playing &&
                  viewer.device.emit == nil && !KeyClicks.shared.isMuted, "viewer still recording or playing")
        try check(AudioDesk.shared.active.isEmpty, "a finished use still holds the audio desk")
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
        try check(AudioDesk.shared.active == [.listening], "a lost microphone still holds the audio desk")
        host.source.onInterruption?(SourceFailure.route)
        try await wait("source interruption") { !viewer.listening && !viewer.status.listening }
        try checkSilent()
        try await recording()
    }

    /// A recording on this device keeps the Mac's audio off, and dictation stops playback.
    func recording() async throws {
        let desk = AudioDesk.shared, starts = viewer.device.starts
        try check(desk.claim(.narration, by: self, stop: {}), "nothing else was using audio")
        viewer.notice = nil
        viewer.setListening(true, quiet: false)
        try check(!viewer.listening && !viewer.device.playing && viewer.notice != nil, "played over a recording")
        viewer.notice = nil
        viewer.setMicrophone(true, useAsDefault: false)
        try check(!viewer.sharingMicrophone && viewer.notice != nil, "opened the microphone over a recording")
        try await Task.sleep(for: .milliseconds(200))
        try check(viewer.device.starts == starts && host.source.emit == nil && !viewer.status.listening,
                  "a refused start reached the microphone or the Mac")
        desk.release(.narration, by: self)
        try checkSilent()

        viewer.setListening(true, quiet: false)
        try await wait("listening after the recording") { viewer.status.listening }
        try check(desk.claim(.dictation, by: self, stop: {}) && !viewer.listening && !viewer.device.playing,
                  "dictation left the Mac playing")
        try check(viewer.resume == nil, "dictation left a card")
        try await wait("Mac told to stop") { !viewer.status.listening && host.source.emit == nil }
        viewer.setListening(true, quiet: false)
        try check(!viewer.listening && desk.active == [.dictation], "played over dictation")
        desk.release(.dictation, by: self)
        try checkSilent()

        // Sound that stopped by itself waits on its card until the recording is over.
        viewer.setListening(true, quiet: false)
        try await wait("listening before a call") { viewer.status.listening }
        viewer.device.onInterruption?(.interruption)
        try check(viewer.resume?.reason == .interruption && desk.active.isEmpty, "a call kept the audio desk")
        try await wait("Mac told about the call") { !viewer.status.listening }
        try check(desk.claim(.narration, by: self, stop: {}), "the card kept the audio desk")
        let sent = packets()
        try check(viewer.resumeListening() && viewer.resumeProblem == .recording && viewer.resume != nil &&
                  !viewer.listening && !viewer.device.playing, "resumed over a recording")
        try check(sent().isEmpty && desk.active == [.narration], "a refused resume reached the Mac")
        desk.release(.narration, by: self)
        // Sound that fails to start leaves the desk free for a recording.
        viewer.device.refusal = .inUse
        try check(viewer.resumeListening() && viewer.resumeProblem == .inUse && desk.active.isEmpty,
                  "a failed start still holds the audio desk")
        viewer.device.refusal = nil
        try check(viewer.resumeListening() && viewer.listening && viewer.resume == nil && desk.active == [.listening],
                  "resume after the recording")
        try await wait("listening after the card") { viewer.status.listening }
        viewer.setListening(false, quiet: false)
        try await wait("stopped by hand") { !viewer.status.listening && host.source.emit == nil }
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
        viewer.viewportChanged(portrait, automatic: true)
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

    func packets() -> () -> [CompanionMessage] {
        var log: [CompanionMessage] = []
        host.watch { message in
            switch message {
            case .feature(CompanionMessage.featureHello, _): break
            case .resize, .restore, .listen, .microphone, .feature: log.append(message)
            default: break
            }
        }
        return { log }
    }

    /// F04: turning the phone changes nothing on the Mac until someone asks.
    func rotation() async throws {
        try await startWorkspace()
        viewer.setListening(true, quiet: true)
        try await wait("audio before rotation") { viewer.status.listening }
        let sent = packets()
        let (created, resized, restores) = (displays.created, displays.sizes.count, displays.restores)
        var sequence: [Data] = []
        viewer.device.received = []
        func play() {
            let next = Data([UInt8(sequence.count), 1])
            sequence.append(next)
            host.source.emit?(next)
        }
        let keyboard = AdaptiveRequest(size: CGSize(width: 500, height: 420), longEdge: 1280, followsViewport: true)!
        for turn in 0..<15 {
            let shape = turn < 10 ? (turn.isMultiple(of: 2) ? portrait : landscape)
                                  : (turn.isMultiple(of: 2) ? keyboard : portrait)
            viewer.viewportChanged(shape, automatic: false)
            try check(viewer.offersResize(to: shape, monitorAttached: false) == (shape != landscape), "offer \(turn)")
            play()
            try await Task.sleep(for: .milliseconds(30))
        }
        try await Task.sleep(for: .milliseconds(1300)) // Past the automatic delay.
        play()
        try await wait("unbroken audio") { viewer.device.received.count == sequence.count }
        try check(viewer.device.received == sequence && viewer.listening && viewer.device.playing, "audio gap")
        try check(sent().isEmpty && displays.sizes.count == resized && displays.created == created &&
                  displays.restores == restores && !viewer.resizing, "rotation reached the Mac")

        try await wait("resize cooldown") { host.canResize }
        let taps = [portrait, portrait, landscape, portrait, landscape].map { viewer.resizeNow($0) }
        try check(taps == [true, false, false, false, false], "repeated taps")
        try check(!viewer.offersResize(to: landscape, monitorAttached: false), "offer while resizing")
        try await wait("explicit resize") { !viewer.resizing && displays.sizes.count == resized + 1 }
        try check(sent() == [.resize(longEdge: portrait.longEdge, aspect: portrait.aspect)] &&
                  viewer.appliedRequest == portrait && !viewer.offersResize(to: portrait, monitorAttached: false),
                  "one explicit resize")
        // Too soon after the last one: the Mac refuses and keeps the display.
        try check(viewer.resizeNow(landscape), "second resize not sent")
        try await wait("refused resize") { !viewer.resizing }
        try check(viewer.appliedRequest == portrait && viewer.offersResize(to: landscape, monitorAttached: false) &&
                  viewer.notice != nil && displays.sizes.count == resized + 1, "refusal must offer the button again")
        try await Task.sleep(for: .milliseconds(1300))
        try check(sent().count == 2, "refused resize was retried")

        // Automatic matching sends once, after the shape settles.
        for shape in [landscape, keyboard, landscape, keyboard, landscape] {
            viewer.viewportChanged(shape, automatic: true)
        }
        try await wait("automatic resize") { displays.sizes.count == resized + 2 && !viewer.resizing }
        try check(sent().count == 3 && viewer.appliedRequest == landscape, "automatic resize count")
        viewer.setListening(false, quiet: false)
        viewer.restoreDisplay()
        try await wait("workspace restored") { viewer.status.displayID == nil && !viewer.resizing }
        try check(viewer.resume == nil, "listening turned off by hand left a card")
    }

    /// F05: one tap, one listen request with the earlier choice, no microphone.
    func resumeListening() async throws {
        enum Cause: CaseIterable { case link, stream, display }
        let expected: [Cause: AudioStop] = [.link: .unknown, .stream: .stream, .display: .display]
        let speaker = AudioRoute([(AudioRoute.builtInSpeaker, "Speaker")])
        for quiet in [true, false] {
            for cause in Cause.allCases {
                viewer.setListening(true, quiet: quiet)
                viewer.setMicrophone(true, useAsDefault: false)
                try await wait("audio before \(cause)") { viewer.status.listening && viewer.status.microphone }
                let starts = viewer.device.starts
                switch cause {
                case .link:
                    viewer.channel?.close()
                    try check(!viewer.listening && viewer.state == .offline, "link loss left audio on")
                case .stream:
                    // Clear of the earlier display change.
                    viewer.forgetDisplayChange()
                    viewer.pause()
                    try replaceCertificate()
                case .display:
                    try await wait("cooldown") { host.canResize }
                    viewer.resizeNow(landscape, starting: true)
                    try await wait("display change") { !viewer.resizing }
                    viewer.pictureStopped(streaming: false, choosingDisplay: false)
                    viewer.pause()
                    try replaceCertificate()
                }
                try check(viewer.resume?.reason == expected[cause] && viewer.quiet == quiet &&
                          viewer.microphoneStopped, "\(cause): \(String(describing: viewer.resume))")
                try check(viewer.resumeListening() && viewer.resumeProblem == .waiting && !viewer.listening,
                          "resume without a companion")
                try await wait("lost session") { !host.connected }
                try await attach()
                try await Task.sleep(for: .milliseconds(60))
                try check(!viewer.listening && viewer.resume != nil && viewer.resumeProblem == nil,
                          "resumed by itself after \(cause)")
                let sent = packets()
                try check(viewer.resumeListening() && viewer.listening && viewer.resume == nil, "resume after \(cause)")
                try await wait("audio after \(cause)") { viewer.status.listening }
                _ = viewer.resumeListening()
                try await Task.sleep(for: .milliseconds(60))
                // On a busy Mac the file features may greet each other only now.
                let asked = sent().filter { if case .feature = $0 { false } else { true } }
                try check(asked == [.listen(enabled: true, quiet: quiet)] && viewer.status.quiet == quiet &&
                          viewer.device.starts == starts && !viewer.sharingMicrophone && !viewer.status.microphone,
                          "\(cause), quiet \(quiet): \(asked)")
            }
        }

        // Headphones disappeared. Ask before the speaker, twice if needed.
        viewer.device.lastRoute = AudioRoute([("BluetoothA2DPOutput", "AirPods Pro")])
        viewer.device.route = speaker
        viewer.device.onInterruption?(.deviceLost)
        viewer.device.onInterruption?(.background)
        try check(viewer.resume?.reason == .deviceLost, "the first cause must stay")
        try await wait("stopped on the Mac") { !viewer.status.listening }
        var sent = packets()
        try check(!viewer.resumeListening() && !viewer.listening && viewer.resume != nil, "speaker needs a yes")
        viewer.device.route = AudioRoute([("Headphones", "Headphones")])
        viewer.device.refusal = .speaker // Moved during activation.
        try check(!viewer.resumeListening() && viewer.resume != nil, "route must be checked again")
        viewer.device.refusal = .inUse
        try check(viewer.resumeListening(allowSpeaker: true) && viewer.resumeProblem == .inUse && viewer.resume != nil,
                  "busy audio must keep the card")
        viewer.device.refusal = nil
        viewer.device.route = speaker
        try check(sent().isEmpty, "a refused resume reached the Mac")
        try check(viewer.resumeListening(allowSpeaker: true) && viewer.resume == nil, "agreed to the speaker")
        try await wait("audio on the speaker") { viewer.status.listening }

        // The Mac's own reasons, and a host that cannot give one.
        host.source.onInterruption?(SourceFailure.route)
        try await wait("Mac output change") { viewer.resume?.reason == .macOutput }
        host.source.refuses = true
        try check(viewer.resumeListening(), "resume after Mac output change")
        try await wait("refused capture") { viewer.resume?.reason == .permission && !viewer.listening }
        sent = packets()
        try await Task.sleep(for: .milliseconds(200))
        try check(!sent().contains(.listen(enabled: true, quiet: false)), "retried after a refusal")
        let report = host.onAudioStop
        host.onAudioStop = nil
        try check(viewer.resumeListening(), "second try")
        try await wait("older host") { viewer.resume?.reason == .unknown }
        host.onAudioStop = report
        host.source.refuses = false

        // A Mac that lost quiet mode still plays, and says so.
        viewer.setListening(true, quiet: true)
        viewer.stopMedia(because: .picture)
        var limited = viewer.status
        limited.supportsQuiet = false
        viewer.injectStaleStatus(limited)
        sent = packets()
        try check(viewer.resumeListening() && viewer.notice != nil, "resume without quiet mode")
        try await wait("plain audio") { sent().contains(.listen(enabled: true, quiet: false)) }

        // Choosing another display is a short gap, not an end.
        viewer.pictureStopped(streaming: true, choosingDisplay: true)
        try check(viewer.listening && viewer.resume == nil, "display choice stopped audio at once")
        viewer.pictureReturned()
        // Stopped on purpose: dictation, the toggle and leaving.
        viewer.stopMedia()
        try check(viewer.resume == nil, "dictation left a card")
        viewer.setListening(true, quiet: false)
        viewer.stop()
        try check(viewer.resume == nil, "leaving left a card")
        try await wait("left") { host.idle }
        try await attach()
        try checkSilent()
    }

    /// F05: what the card says about the microphone and Quiet on Mac is true now.
    func listeningCard() async throws {
        // The Mac's output changes. Only listening stops, so the microphone is live.
        viewer.setListening(true, quiet: false)
        viewer.setMicrophone(true, useAsDefault: false)
        try await wait("audio both ways") { viewer.status.listening && viewer.status.microphone && viewer.device.emit != nil }
        host.source.onInterruption?(SourceFailure.route)
        try await wait("card while talking") { viewer.resume?.reason == .macOutput && !viewer.listening }
        let heard = host.sink.received.count
        viewer.device.emit?(Data([9, 9]))
        try await wait("voice after the card") { host.sink.received.count == heard + 1 }
        try check(viewer.sharingMicrophone && viewer.resume?.hadMicrophone == true && !viewer.microphoneStopped,
                  "card says the live microphone is off")
        viewer.setMicrophone(false, useAsDefault: false)
        try check(viewer.microphoneStopped, "card does not say the microphone is off")
        viewer.setMicrophone(true, useAsDefault: false)
        try check(!viewer.microphoneStopped, "card kept the old line")
        viewer.setMicrophone(false, useAsDefault: false)

        // The switch and Resume share one choice, whichever is used last.
        for wanted in [true, false] {
            try check(viewer.resume != nil && viewer.quiet != wanted, "choice before \(wanted)")
            let sent = packets()
            viewer.setQuiet(wanted)
            try check(viewer.quiet == wanted && !viewer.listening, "switch without listening")
            try check(viewer.resumeListening(), "resume with quiet \(wanted)")
            try await wait("quiet \(wanted)") { viewer.status.listening && viewer.status.quiet == wanted }
            // Turning the microphone off above may still be arriving.
            let asked = sent().filter { $0 != .microphone(enabled: false, useAsDefault: false) }
            try check(asked == [.listen(enabled: true, quiet: wanted)] && host.source.quiet == wanted &&
                      viewer.quiet == wanted, "switch and Mac disagree: \(asked)")
            viewer.stopMedia(because: .picture)
            try await wait("stopped on the Mac") { !viewer.status.listening }
            try check(!viewer.status.quiet && viewer.quiet == wanted, "the switch lost the choice")
        }
        // While listening the switch acts at once.
        try check(viewer.resumeListening(), "resume before switching")
        try await wait("aloud") { viewer.status.listening && !viewer.status.quiet }
        viewer.setQuiet(true)
        try await wait("switched while listening") { viewer.status.quiet && host.source.quiet }
        viewer.stop()
        try check(!viewer.quiet, "a new session starts with the choice off")
        try await wait("left") { host.idle }
        try await attach()
        try checkSilent()
    }

    /// F06: a display number, only while asked for, never to an older host.
    func focusedDisplay() async throws {
        let sent = packets()
        try await Task.sleep(for: .milliseconds(150))
        try check(focusReads == 0, "looked before the viewer asked")
        macFocus = 2
        viewer.wantsFocusedDisplay = true
        try await wait("focused display") { viewer.focusedDisplay == 2 }
        macFocus = nil // A password manager, for example.
        try await wait("private app") { viewer.focusedDisplay == nil }
        macFocus = 3
        try await wait("third display") { viewer.focusedDisplay == 3 }
        viewer.pause()
        try check(viewer.focusedDisplay == nil, "stale display after a pause")
        try await wait("paused") { !host.connected }
        var reads = focusReads
        try await Task.sleep(for: .milliseconds(150))
        try check(focusReads == reads, "kept looking after the viewer left")
        try await attach()
        try await wait("asked again after the restart") { viewer.focusedDisplay == 3 }
        viewer.wantsFocusedDisplay = false
        try check(viewer.focusedDisplay == nil, "switched off but still pointing")
        try await Task.sleep(for: .milliseconds(100))
        reads = focusReads
        try await Task.sleep(for: .milliseconds(150))
        try check(focusReads == reads, "kept looking after it was switched off")
        let asked = sent().filter { if case .feature("focus-display", _) = $0 { true } else { false } }.count
        try check(asked == 3, "requests to the Mac: \(sent())")

        var older = viewer.status
        older.features = nil
        viewer.injectStaleStatus(older)
        viewer.wantsFocusedDisplay = true
        viewer.wantsFocusedDisplay = false
        let before = sent().count
        try await Task.sleep(for: .milliseconds(100))
        try check(sent().count == before && host.connected, "sent to a host without the feature")
        viewer.stop()
        try await wait("left the older host") { host.idle }
        try await attach()
    }

    /// A viewer from before features decodes none of them and would hang up.
    func olderViewer() async throws {
        viewer.stop()
        try await wait("newer viewer left") { host.idle }
        guard let key = MemoryKey.load(account: MemoryKey.viewerAccount(address: Loopback.address)) else {
            throw Failure(description: "missing pairing")
        }
        let old = CompanionLink(NWConnection(host: .init(Loopback.address), port: Loopback.port,
                                             using: Loopback.parameters(key: key)))
        var received: [CompanionMessage] = []
        old.onMessage = { received.append($0) }
        old.start()
        defer { old.close() }
        try await wait("older viewer link") { old.ready && host.peer != nil }
        old.send(.attach(fingerprint: fingerprint))
        old.send(.listen(enabled: true, quiet: false))
        try await wait("older viewer audio") { host.status.listening }
        macFocus = 2
        host.source.onInterruption?(SourceFailure.route)
        try await wait("older viewer issue") { received.contains(.issue(.audioUnavailable)) }
        // Changes on the Mac that a newer viewer hears about at once.
        try FileManager.default.removeItem(at: driver)
        cover.engineOutput("INFO viewer{id=4}: stream: SetActiveDisplay display_id=Some(1)\n")
        try await Task.sleep(for: .milliseconds(250))
        cover.engineOutput("INFO viewer{id=4}: stream: encoder starting display_id=Some(71) fps=30\n")
        // Nor may it darken a screen, since it could not be told about it.
        old.send(.feature(name: ScreenCoverMessage.name, payload: try JSONEncoder().encode(ScreenCoverRequest(dark: true))))
        try await Task.sleep(for: .milliseconds(150))
        try check(screens.covers.isEmpty, "covered for a viewer that never said hello")
        try installDriver()
        let features = received.filter { if case .feature = $0 { true } else { false } }
        try check(features.isEmpty && old.ready, "sent a feature nobody asked for: \(features)")
        old.close()
        try await wait("older viewer left") { host.idle }
        try await attach()
    }

    /// B12: one display per connection, whatever the stream does afterwards.
    func workspaceStart() async throws {
        var machine = WorkspaceStart()
        var streaming = true
        func feed() {
            let status = viewer.status
            let refused = viewer.ready && !viewer.resizing && status.displayID == nil
            let now = WorkspaceStart.Conditions(streaming: streaming, ready: viewer.ready,
                supported: status.supportsDisplay, present: status.displayID != nil, request: landscape,
                settled: refused || viewer.ready && status.displayID != nil)
            if let request = machine.update(now, at: .now) { viewer.resizeNow(request, starting: true) }
        }
        func settle(_ message: String, until condition: () -> Bool) async throws {
            try await wait(message) { feed(); return condition() }
        }
        let created = displays.created
        try await wait("cooldown") { host.canResize }
        machine.arm()
        try await settle("started once") { viewer.status.displayID == displays.id && machine.phase == .done }
        try check(displays.created == created + 1, "display count on connect")
        for _ in 0..<2 {
            streaming = false
            viewer.pause()
            feed()
            try replaceCertificate()
            streaming = true
            machine.arm()
            try await attach()
            for _ in 0..<20 { feed(); try await Task.sleep(for: .milliseconds(20)) }
        }
        try check(displays.created == created + 1 && viewer.status.displayID == displays.id, "restart made another")
        viewer.restoreDisplay()
        try await settle("restored by hand") { viewer.status.displayID == nil && !viewer.resizing }
        viewer.pause()
        try await wait("paused after restore") { !host.connected }
        try await attach()
        for _ in 0..<25 { feed(); try await Task.sleep(for: .milliseconds(20)) }
        try check(displays.created == created + 1 && !displays.isAdaptive, "started again without being asked")
    }

    func terminate() async throws {
        let restores = displays.restores
        try await startWorkspace()
        try await startAudio()
        try await darken()
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
        try await wait("host termination") { host.stopped && viewer.state == .offline }
        try checkCleared(.offline)
        try check(screens.covers.isEmpty, "covers survived termination")
        try check(displays.restores == restores + 1, "termination did not restore exactly once")
        try check(remembered == [MemoryKey.viewerAccount(address: Loopback.address)], "verified address forgotten early")
        var forgot = false
        viewer.onForget = { forgot = true }
        viewer.macName = "Studio"
        viewer.forget()
        try check(forgot && remembered.isEmpty && !viewer.requiresIdentity(Loopback.address), "forget kept the check")
        try check(ViewReferenceStore.shared.forgotten == [[Loopback.address, "Studio"]],
                  "a forgotten pairing kept its remembered view")
        try check(coverSwitch.allowed && sample.pairingsEnded == 1, "a lost link withdrew a permission")
        host.revoke()
        try check(!coverSwitch.allowed && sample.pairingsEnded == 2, "a permission outlived its pairing")
        try checkCleared(.unpaired)
        try check(!host.enabled && MemoryDefaults.standard.values.isEmpty &&
                  MemoryKey.load(account: "host") == nil &&
                  MemoryKey.load(account: MemoryKey.viewerAccount(address: Loopback.address)) == nil,
                  "pairing survived forget or revoke")
    }
}
