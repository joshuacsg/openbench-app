import AppKit
import ApplicationServices
import Network

/// Only the QR code establishes a pairing. An attachment also has to present
/// the certificate of the current flux-host process before it can send actions.
struct StreamAttachment {
    private(set) var fingerprint: String?
    private(set) var attached = false
    private(set) var deadline: ContinuousClock.Instant?

    mutating func replaceStream(now: ContinuousClock.Instant = .now) {
        fingerprint = nil
        pause(now: now)
    }

    mutating func setCertificate(_ value: String) {
        guard CompanionMessage.validFingerprint(value) else { return }
        if fingerprint != value { attached = false }
        fingerprint = value
    }

    mutating func attach(_ value: String) -> Bool {
        attached = fingerprint == value
        if attached { deadline = nil }
        return attached
    }

    mutating func pause(now: ContinuousClock.Instant = .now) {
        attached = false
        // Don't extend the lease on repeated pause messages.
        if deadline == nil { deadline = now.advanced(by: .seconds(20)) }
    }

    func expired(now: ContinuousClock.Instant = .now) -> Bool {
        deadline.map { now >= $0 } ?? false
    }
}

/// An optional capability behind the paired link. `attached` arrives once the
/// viewer has both attached to the current stream and said that it understands
/// feature packets, so it is safe to send right away. An older viewer never gets
/// that far: enforce rules on the Mac without waiting for `attached`. `detached`
/// also covers a stream restart, a revoked pairing and a lost link, so release
/// everything there.
@MainActor
protocol HostFeature: AnyObject {
    static var name: String { get }
    func attached(_ reply: HostFeatureReply)
    func receive(_ payload: Data)
    func detached()
    /// Whether `receive` still runs in View only. Say so only for a feature
    /// that can't change anything on this Mac.
    static var worksInViewOnly: Bool { get }
    /// The same rule for one message, for a feature that also has harmless ones.
    /// Follows `worksInViewOnly` unless a feature says otherwise.
    func worksInViewOnly(_ payload: Data) -> Bool
    /// View only was just switched on. Stop anything that is still acting on
    /// this Mac. The engine stops its own input, not what this app posts.
    func controlBlocked()
    /// The pairing was removed, or a new one is about to replace it. Withdraw
    /// what the owner allowed, so the next device doesn't inherit it. Not called
    /// at launch: a locked Keychain also looks like no pairing.
    func pairingEnded()
}

extension HostFeature {
    static var worksInViewOnly: Bool { false }
    func worksInViewOnly(_ payload: Data) -> Bool { Self.worksInViewOnly }
    func controlBlocked() {}
    func pairingEnded() {}
}

/// Sends to the viewer that was attached when this value was created. It goes
/// quiet after that attachment ends instead of reaching a later viewer.
@MainActor
final class HostFeatureReply {
    private let name: String
    private var link: CompanionLink?
    init(name: String, link: CompanionLink?) { (self.name, self.link) = (name, link) }

    @discardableResult
    func send<Value: Encodable>(_ value: Value) -> Bool {
        guard let link, link.ready, let payload = try? JSONEncoder().encode(value),
              CompanionMessage.validFeature(name, payload) else { return false }
        link.send(.feature(name: name, payload: payload))
        return true
    }

    fileprivate func retire() { link = nil }
}

/// The feature that decides which paired viewer has the one link. `HostCompanion`
/// asks it about viewers that aren't attached. See HostHandoff.
@MainActor
protocol SessionDoor: HostFeature {
    /// False while the place is kept for a viewer whose link just broke.
    var isOpen: Bool { get }
    /// Nobody is attached, but the place is spoken for during a few seconds.
    var isKept: Bool { get }
    /// The attached device, if it can be asked to hand over.
    var holder: String? { get }
    func entered()
    func left()
    /// Stream stopped or pairing was revoked.
    func closed()
    /// A packet for this feature from a viewer that isn't attached.
    func knock(_ payload: Data, from link: CompanionLink)
    /// Whether this viewer is waiting for an answer, so its link stays open.
    func keeps(_ link: CompanionLink) -> Bool
    func lost(_ link: CompanionLink)
    /// It reached the current stream. True only once, after an approval.
    func arrived(_ link: CompanionLink) -> Bool
}

/// What a person can stop from the Mac's menu.
enum MediaShare: String, Encodable { case listening, microphone }

@MainActor
final class HostCompanion: ObservableObject {
    private static let enabledKey = "host.companion.enabled.v1"
    private static let keyAccount = "host"
    private static let deletionKey = "host.companion.deleteKey.v1"
    private let displays: VirtualDisplayManager
    private var key: CompanionKey?
    private var listener: NWListener?
    /// Keep busy viewers here until they leave or become the attached viewer.
    /// Stop and Revoke must reach them even while a handoff is being decided.
    private var pending: [UUID: CompanionLink] = [:]
    private var departing: [UUID: CompanionLink] = [:]
    private var link: CompanionLink?
    let clipboard = CompanionClipboard()

    func sendText(_ text: String, completion: @escaping (Bool) -> Void) {
        clipboard.send(text, over: connected ? link : nil, completion: completion)
    }

    private var features: [(name: String, feature: any HostFeature)] = []
    private var replies: [HostFeatureReply] = []

    /// Register before the first stream starts. Order is the advertised order.
    func register<Feature: HostFeature>(_ feature: Feature) {
        precondition(Feature.name != CompanionMessage.featureHello && !features.contains { $0.name == Feature.name })
        features.append((Feature.name, feature))
    }

    func feature<Feature: HostFeature>(_ type: Feature.Type) -> Feature? {
        features.lazy.compactMap { $0.feature as? Feature }.first
    }

    private var door: (any SessionDoor)? { features.lazy.compactMap { $0.feature as? any SessionDoor }.first }
    /// What a device's proof is bound to. Nil unless a viewer is attached.
    var sessionSecret: Data? { attachment.attached ? link?.sessionSecret : nil }
    var streamFingerprint: String? { attachment.fingerprint }

    private func attachFeatures() {
        guard replies.isEmpty else { return } // A repeated hello keeps running features.
        for entry in features {
            let reply = HostFeatureReply(name: entry.name, link: link)
            replies.append(reply)
            entry.feature.attached(reply)
        }
    }

    private func detachFeatures() {
        guard !replies.isEmpty else { return }
        for reply in replies { reply.retire() }
        replies = []
        for entry in features { entry.feature.detached() }
    }

    /// For deriving the engine's key. Never send or log this one.
    var pairingKey: Data? { enabled ? key?.data : nil }
    var onPairingCreated: (() -> Void)?
    var onRevoke: (() -> Void)?

    /// View only: refuse everything a paired viewer could change here.
    var blocksControl = false {
        didSet {
            guard blocksControl, !oldValue else { return }
            for entry in features { entry.feature.controlBlocked() }
            guard status.microphone else { return }
            stopMicrophone()
            publish(force: true)
        }
    }

    private func refuses(_ message: CompanionMessage) -> Bool {
        guard blocksControl else { return false }
        switch message {
        case .runMenu: report(.commandUnavailable)
        case .moveWindow: report(.windowUnavailable)
        case .resize: report(.displayUnavailable)
        case .microphone(true, _): report(.microphoneUnavailable)
        case .clipboard(let id, _): link?.send(.clipboardReceipt(id: id, copied: false))
        case .feature(CompanionMessage.featureHello, _): return false // Features carry the notice itself.
        case .feature(let name, let payload):
            guard let entry = features.first(where: { $0.name == name }) else { return true }
            return !entry.feature.worksInViewOnly(payload)
        default: return false
        }
        return true
    }

    private var attachment = StreamAttachment()
    private var commands = MacCommands()
    /// The only microphone writer in this app. The driver test uses it too.
    let output: MicrophoneOutput
    private let audio = MacAudioSource()
    /// Runs before the viewer hears that audio is unavailable.
    var onAudioStop: ((Error) -> Void)?
    var onStoppedHere: ((MediaShare) -> Void)?
    private var updating: Task<Void, Never>?
    private var startingAudio: Task<Void, Never>?
    private var readingCertificate: Task<Void, Never>?
    private var streaming = false
    private var lastSent: CompanionStatus?
    private var lastResize: ContinuousClock.Instant?
    private var lastMenu: ContinuousClock.Instant?
    @Published private(set) var enabled = false
    @Published private(set) var connected = false
    @Published private(set) var status = CompanionStatus()
    @Published private(set) var notice: String?

    init(displays: VirtualDisplayManager, output: MicrophoneOutput? = nil) {
        (self.displays, self.output) = (displays, output ?? MicrophoneOutput())
        if UserDefaults.standard.bool(forKey: Self.enabledKey) {
            key = CompanionKey.load(account: Self.keyAccount)
            enabled = key != nil
            if !enabled { notice = String(localized: "Unlock your Mac or pair the viewer again.") }
        } else if UserDefaults.standard.bool(forKey: Self.deletionKey) { _ = deleteKey() }
        audio.onInterruption = { [weak self] error in
            self?.stopListening()
            self?.onAudioStop?(error)
            self?.report(.audioUnavailable)
        }
        self.output.onDeviceLost = { [weak self] in
            self?.stopMicrophone()
            self?.status.supportsMicrophone = false
            self?.report(.microphoneUnavailable)
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                                object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
    }

    /// Keep the pairing display outside the captured session.
    func pairingCode(address: String) -> String? {
        guard !streaming else { return nil }
        if key == nil {
            guard let created = CompanionKey.generate(), created.save(account: Self.keyAccount) else {
                notice = String(localized: "Couldn’t save a pairing key. Check Keychain access and app signing.")
                return nil
            }
            // The old key may have been unreadable, and so never revoked.
            endPairing()
            key = created
            enabled = true
            UserDefaults.standard.set(true, forKey: Self.enabledKey)
            // Saving replaced the old key, if it was still there.
            UserDefaults.standard.removeObject(forKey: Self.deletionKey)
            onPairingCreated?()
        }
        notice = nil
        return key?.code(address: address)
    }

    @discardableResult
    func revoke() -> Bool {
        enabled = false
        UserDefaults.standard.removeObject(forKey: Self.enabledKey)
        key = nil
        onRevoke?()
        endPairing()
        shutDownListener()
        return deleteKey()
    }

    private func endPairing() {
        for entry in features { entry.feature.pairingEnded() }
    }

    /// Access is already off. A locked Keychain only delays the deletion, so
    /// remember it and try again on the next launch.
    private func deleteKey() -> Bool {
        let deleted = CompanionKey.remove(account: Self.keyAccount)
        if deleted { UserDefaults.standard.removeObject(forKey: Self.deletionKey) }
        else { UserDefaults.standard.set(true, forKey: Self.deletionKey) }
        notice = deleted ? nil : String(localized: "Access is off. Unlock Keychain to remove the old key.")
        return deleted
    }

    var keyPresence: KeyPresence { CompanionKey.presence(account: Self.keyAccount) }
    var isListening: Bool { listener != nil || link != nil || !pending.isEmpty || !departing.isEmpty }

    /// Called for each subprocess launch. An intentional display restart keeps
    /// the authenticated viewer and temporary screen, but stops audio at once.
    func start(certificateURL: URL) {
        streaming = true
        guard enabled, let key else { return }
        replacingStream()
        if listener == nil { listen(key) }
        readingCertificate = Task { [weak self] in
            for _ in 0..<100 {
                guard !Task.isCancelled, let self else { return }
                if let pem = try? String(contentsOf: certificateURL, encoding: .utf8),
                   let fingerprint = CompanionMessage.fingerprint(pem: pem) {
                    self.attachment.setCertificate(fingerprint)
                    return
                }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            self?.notice = String(localized: "Couldn’t read the stream certificate. Restart streaming to retry.")
        }
    }

    func replacingStream() {
        readingCertificate?.cancel()
        readingCertificate = nil
        if link != nil { attachment.replaceStream() } else { attachment = StreamAttachment() }
        suspend()
    }

    func stop() {
        streaming = false
        shutDownListener()
        if enabled { notice = nil }
    }

    private func shutDownListener() {
        readingCertificate?.cancel()
        readingCertificate = nil
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        let attempts = pending.values
        pending = [:]
        for attempt in attempts { attempt.close() }
        let leaving = departing.values
        departing = [:]
        for previous in leaving { previous.close() }
        disconnect()
        door?.closed()
        attachment = StreamAttachment()
    }

    private func listen(_ key: CompanionKey) {
        do {
            let parameters = CompanionLink.parameters(key: key)
            parameters.allowLocalEndpointReuse = true
            let service = try NWListener(using: parameters, on: CompanionLink.port)
            service.newConnectionHandler = { [weak self, weak service] connection in
                MainActor.assumeIsolated {
                    guard let self, let service, self.listener === service else { connection.cancel(); return }
                    self.accept(connection)
                }
            }
            service.stateUpdateHandler = { [weak self, weak service] state in
                MainActor.assumeIsolated {
                    guard let self, let service, self.listener === service else { return }
                    switch state {
                    case .ready: self.notice = nil
                    case .failed:
                        self.shutDownListener()
                        self.notice = String(localized: "Pairing port 9003 is unavailable. Restart streaming to retry.")
                    default: break
                    }
                }
            }
            listener = service
            service.start(queue: .main)
        } catch {
            notice = String(localized: "Couldn’t start the companion. Restart streaming to retry.")
        }
    }

    private func accept(_ connection: NWConnection) {
        guard streaming, enabled, pending.count < 3 else { connection.cancel(); return }
        let id = UUID()
        let candidate = CompanionLink(connection)
        pending[id] = candidate
        candidate.onReady = { [weak self, weak candidate] in
            guard let self, let candidate, self.pending[id] === candidate else { return }
            guard self.link == nil, self.door?.isOpen != false else {
                candidate.send(.issue(.busy))
                self.answerIdentity(of: candidate, id: id)
                return
            }
            self.pending[id] = nil
            self.door?.entered()
            self.link = candidate
            self.attachment.pause()
            candidate.onMessage = { [weak self] message in self?.receive(message) }
            self.beginUpdates()
        }
        candidate.onClose = { [weak self, weak candidate] in
            guard let self, let candidate else { return }
            self.pending[id] = nil
            if self.link === candidate { self.disconnect() } else { self.door?.lost(candidate) }
        }
        candidate.start()
    }

    /// The attached viewer agreed to hand over, and this one has reached the
    /// current stream. Nothing more is read from the old link, whatever its own
    /// screen shows. It stays open for a moment so that its notice gets out.
    private func replaceViewer(with candidate: CompanionLink) {
        if let old = link {
            let id = UUID()
            departing[id] = old
            old.onMessage = nil
            old.onClose = { [weak self] in self?.departing[id] = nil }
            Task { [weak old] in
                try? await Task.sleep(for: .milliseconds(1200))
                old?.close()
            }
        }
        suspend()
        let certificate = attachment.fingerprint
        attachment = StreamAttachment()
        if let certificate { attachment.setCertificate(certificate) }
        attachment.pause()
        lastResize = nil
        lastMenu = nil
        link = candidate
        candidate.onMessage = { [weak self] message in self?.receive(message) }
        beginUpdates()
    }

    /// A second viewer gets no controls, but it needs to know whether the
    /// certificate it sees is this Mac's. `busy` went first, so a viewer that
    /// predates the answer has hung up. One answer, then close, unless it asks
    /// the attached viewer to hand over.
    private func answerIdentity(of candidate: CompanionLink, id: UUID) {
        var answered = false
        candidate.onMessage = { [weak self, weak candidate] message in
            guard let self, let candidate, self.pending[id] === candidate else { return }
            if case .feature(let name, let payload) = message, answered, let door = self.door, name == type(of: door).name {
                door.knock(payload, from: candidate)
                return
            }
            guard case .attach(let asked) = message, let current = self.attachment.fingerprint else { return }
            if answered {
                guard asked == current, self.door?.arrived(candidate) == true else { return }
                self.pending[id] = nil
                self.replaceViewer(with: candidate)
                self.receive(message)
                return
            }
            let matches = asked == current
            guard let payload = try? JSONEncoder().encode(HostIdentityAnswer(
                fingerprint: current, matches: matches, holder: matches ? self.door?.holder : nil,
                kept: matches && self.door?.isKept == true ? true : nil)) else { return }
            // A viewer on the wrong stream gets only the identity verdict.
            // It cannot continue into a move or learn the other device's name.
            if matches { answered = true } else { candidate.onMessage = nil }
            candidate.send(.feature(name: HostIdentityAnswer.feature, payload: payload))
        }
        Task { [weak self, weak candidate] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard let self, let candidate, self.pending[id] === candidate else { return }
            if self.door?.keeps(candidate) != true { candidate.close() }
        }
    }

    private func beginUpdates() {
        updating?.cancel()
        updating = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
                guard let self else { return }
                if self.attachment.expired() { self.disconnect(); return }
                if self.attachment.attached { self.publish() }
            }
        }
    }

    private func suspend() {
        detachFeatures()
        clipboard.cancel()
        connected = false
        commands = MacCommands()
        stopListening()
        stopMicrophone()
        lastSent = nil
        status = CompanionStatus(displayID: displays.isAdaptive ? status.displayID : nil)
    }

    private func disconnect() {
        let old = link
        link = nil
        old?.close()
        updating?.cancel()
        updating = nil
        // A new peer must get its own attachment window.
        let certificate = attachment.fingerprint
        attachment = StreamAttachment()
        if let certificate { attachment.setCertificate(certificate) }
        displays.endAdaptiveDisplay()
        lastResize = nil
        lastMenu = nil
        suspend()
        if old != nil { door?.left() }
    }

    private func receive(_ message: CompanionMessage) {
        if case .attach(let fingerprint) = message {
            guard attachment.attach(fingerprint) else {
                suspend()
                // Stay silent until the certificate has been read. A viewer
                // takes a denial to mean that it reached another Mac.
                if attachment.fingerprint != nil { link?.send(.issue(.differentStream)) }
                attachment.pause()
                return
            }
            status.streamFingerprint = fingerprint
            connected = true
            status.features = features.map(\.name)
            status.supportsDisplay = displays.isSupported
            if #available(macOS 14.2, *) { status.supportsQuiet = true }
            status.supportsMicrophone = output.isInstalled
            publish(force: true)
            return
        }
        if case .pause = message {
            attachment.pause()
            suspend()
            return
        }
        guard attachment.attached, !refuses(message) else { return }
        switch message {
        case .clipboard, .clipboardReceipt:
            clipboard.process(message, over: link)
        case .listCommands:
            let now = ContinuousClock.now
            guard lastMenu.map({ $0.duration(to: now) >= .milliseconds(250) }) ?? true else { return }
            lastMenu = now
            let current = commands.context()
            let choices = commands.commands()
            if commands.context().bundleID == current.bundleID {
                link?.send(.commands(bundleID: current.bundleID, paths: choices))
            }
        case .runMenu(let bundle, let path):
            do { try commands.run(path: path, bundleID: bundle) }
            catch { report(.commandUnavailable) }
        case .moveWindow(let target):
            do {
                if let target { try commands.moveWindow(to: target) }
                else { try commands.moveWindowToNextDisplay() }
            } catch { report(.windowUnavailable) }
        case .resize(let edge, let aspect):
            let now = ContinuousClock.now
            guard lastResize.map({ $0.duration(to: now) >= .milliseconds(450) }) ?? true else {
                report(.displayUnavailable)
                return
            }
            lastResize = now
            do {
                status.displayID = try displays.beginAdaptiveDisplay(longEdge: edge, aspect: aspect)
                publish(force: true)
            } catch { report(.displayUnavailable) }
        case .restore:
            displays.endAdaptiveDisplay()
            status.displayID = nil
            publish(force: true)
        case .listen(let enabled, let quiet):
            setListening(enabled, quiet: quiet)
        case .microphone(let enabled, let useAsDefault):
            stopMicrophone()
            if enabled {
                do {
                    try output.start(useAsDefault: useAsDefault)
                    status.microphone = true
                    status.defaultInput = useAsDefault
                } catch { report(.microphoneUnavailable); return }
            }
            publish(force: true)
        case .pcm(let bytes):
            if status.microphone { output.push(bytes) }
        case .feature(CompanionMessage.featureHello, _):
            attachFeatures()
        case .feature(let name, let payload):
            guard !replies.isEmpty else { return }
            features.first { $0.name == name }?.feature.receive(payload)
        default: break
        }
    }

    private func setListening(_ enabled: Bool, quiet: Bool) {
        stopListening()
        guard enabled else { publish(force: true); return }
        startingAudio = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            do {
                try await self.audio.start(quiet: quiet) { [weak self] bytes in
                    guard let self, self.connected, self.status.listening else { return }
                    self.link?.send(.pcm(bytes))
                }
                guard !Task.isCancelled, self.connected else { return }
                self.status.listening = true
                self.status.quiet = quiet
                self.publish(force: true)
            } catch {
                if !Task.isCancelled {
                    self.onAudioStop?(error)
                    self.report(.audioUnavailable)
                }
            }
        }
    }

    private func stopListening() {
        startingAudio?.cancel()
        startingAudio = nil
        audio.stop()
        status.listening = false
        status.quiet = false
    }

    // MARK: - Stops from the Mac's menu

    func stopAudio() {
        stopListening()
        onStoppedHere?(.listening)
        publish(force: true)
    }

    func stopPhoneMicrophone() {
        stopMicrophone()
        onStoppedHere?(.microphone)
        publish(force: true)
    }

    func removeTemporaryDisplay() {
        displays.endAdaptiveDisplay()
        status.displayID = nil
        publish(force: true)
    }

    /// Nil when the phone never replaced the default input.
    var previousInputRestored: Bool? { output.previousInputRestored }
    var phoneIsDefaultInput: Bool { output.isDefaultInput }

    private func stopMicrophone() {
        output.stop()
        status.microphone = false
        status.defaultInput = false
    }

    /// The driver can appear, or refuse this host, while a viewer is attached.
    func setMicrophoneAvailable(_ available: Bool) {
        guard connected, status.supportsMicrophone != available, available || !status.microphone else { return }
        status.supportsMicrophone = available
        publish(force: true)
    }

    private func report(_ issue: CompanionIssue) {
        link?.send(.issue(issue))
        publish(force: true)
    }

    private func publish(force: Bool = false) {
        guard attachment.attached else { return }
        var next = status
        if !displays.isAdaptive { next.displayID = nil }
        next.accessibility = AXIsProcessTrusted()
        let app = commands.context()
        next.bundleID = app.bundleID
        next.appName = app.name
        next.textFocused = app.textFocused
        if next != status { status = next }
        if force || next != lastSent {
            lastSent = next
            link?.send(.status(next))
        }
    }
}
