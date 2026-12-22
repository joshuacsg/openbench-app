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
    func probe() -> OSStatus? { noErr }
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
    let screens = SessionScreens()
    var coverTime = ContinuousClock.now
    lazy var cover = ScreenCoverFeature(
        cover: ScreenCoverController(system: screens, allowed: true, now: { [unowned self] in coverTime }, save: { _ in }),
        temporary: { 71 }, virtual: { [] }, engine: { nil })
    var macFocus: UInt32?
    var focusReads = 0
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
        host.register(cover)
        try installDriver()
        let setup = MicrophoneSetup(driver: driver, resources: nil, output: MicrophoneOutput(), open: { _ in })
        host.register(MicrophoneSetupFeature(setup: setup, interval: .milliseconds(100)) { [host] in host.setMicrophoneAvailable($0) })
        let audioStop = AudioStopFeature()
        host.register(audioStop)
        host.onAudioStop = { audioStop.report(MacAudioStop($0)) }
        host.onStoppedHere = { audioStop.stoppedHere($0) }
        host.register(FocusDisplayFeature(every: .milliseconds(40)) { [weak self] in
            self?.focusReads += 1
            return self?.macFocus
        })
        try installFiles()
        viewer.verifiedHosts = verified
        viewer.onIdentity = { [unowned self] in verdicts.append($0); asked.append($1) }
        try await pair()
        try await features()
        try await identity()
        try await busyIdentity()
        try await files()
        try await copyText()
        try await actions()
        try await adaptive()
        try await covers()
        try await microphoneSetup()
        try await media()
        try await stopsOnTheMac()
        try await endTime()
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
        try await wait("driver state") { viewer.microphoneSetup.state == .untested && viewer.status.supportsMicrophone }
        try FileManager.default.removeItem(at: driver)
        try await wait("missing driver") { viewer.microphoneSetup.state == .missing && !viewer.status.supportsMicrophone }
        try installDriver()
        try await wait("driver is back") { viewer.microphoneSetup.state == .untested && viewer.status.supportsMicrophone }
        try check(host.sink.starts.isEmpty && host.sink.received.isEmpty && viewer.device.starts == 0 &&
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
                try check(sent() == [.listen(enabled: true, quiet: quiet)] && viewer.status.quiet == quiet &&
                          viewer.device.starts == starts && !viewer.sharingMicrophone && !viewer.status.microphone,
                          "\(cause), quiet \(quiet): \(sent())")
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
        host.revoke()
        try checkCleared(.unpaired)
        try check(!host.enabled && MemoryDefaults.standard.values.isEmpty &&
                  MemoryKey.load(account: "host") == nil &&
                  MemoryKey.load(account: MemoryKey.viewerAccount(address: Loopback.address)) == nil,
                  "pairing survived forget or revoke")
    }
}
