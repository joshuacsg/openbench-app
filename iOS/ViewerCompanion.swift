import Foundation
import Network

/// Snap tiny aspect changes (safe areas and fractional points) to avoid a
/// WindowServer change and a stream restart on every layout pass.
struct AdaptiveRequest: Equatable {
    static let sizes = [960, 1120, 1280, 1440]
    let longEdge: Int
    let aspect: Double

    init?(size: CGSize, longEdge: Int, followsViewport: Bool) {
        guard Self.sizes.contains(longEdge), size.width.isFinite, size.height.isFinite,
              size.width >= 80, size.height >= 80 else { return nil }
        self.longEdge = longEdge
        guard followsViewport else { aspect = 1.6; return }
        let ratio = size.width / size.height
        let edge = Double(longEdge)
        let short = min(edge, max(480, ((ratio >= 1 ? edge / ratio : edge * ratio) / 8).rounded() * 8))
        aspect = ratio >= 1 ? edge / short : short / edge
    }

    var points: String {
        let width = aspect >= 1 ? Double(longEdge) : Double(longEdge) * aspect
        let height = aspect >= 1 ? Double(longEdge) / aspect : Double(longEdge)
        return "\(Int(width.rounded())) × \(Int(height.rounded()))"
    }
}

/// Whether to offer one tap that gives the Mac's temporary display the shape
/// of the viewer. Never offer something that could not run right now.
enum ResizeOffer {
    static func visible(display: UInt32?, request: AdaptiveRequest?, applied: AdaptiveRequest?,
                        resizing: Bool, monitorAttached: Bool, ready: Bool) -> Bool {
        guard ready, display != nil, let request, !resizing, !monitorAttached else { return false }
        return request != applied
    }
}

#if os(iOS)
import SwiftUI

@MainActor
final class ViewerCompanion: ObservableObject {
    enum State: Equatable { case unpaired, connecting, ready, offline, missingCertificate, busy }

    @Published private(set) var state: State = .unpaired
    @Published private(set) var status = CompanionStatus()
    @Published private(set) var menuPaths: [[String]] = []
    @Published private(set) var listening = false
    @Published private(set) var sharingMicrophone = false
    @Published private(set) var resizing = false
    @Published var notice: String?
    private var address: String?
    /// The Mac's saved name, which outlasts a change of network address.
    var macName = ""
    private var fingerprint: String?
    private var link: CompanionLink?
    let clipboard = CompanionClipboard()

    /// The stream's input gate. Menu, window and clipboard actions reach the
    /// Mac without the stream, so they ask here as well.
    var acceptsInput: () -> Bool = { true }

    func sendText(_ text: String, completion: @escaping (Bool) -> Void) {
        guard acceptsInput() else { completion(false); return }
        clipboard.send(text, over: ready ? link : nil, completion: completion)
    }

    /// Handlers for optional capabilities, by name. `payload` is nil when the
    /// attachment ends for any reason, so drop pending work and state there.
    private var features: [String: (_ payload: Data?) -> Void] = [:]

    func onFeature(_ name: String, _ handler: ((_ payload: Data?) -> Void)?) { features[name] = handler }

    /// The Mac lists what it accepts. An older host closes the link on an
    /// unknown packet, so never send a name it did not advertise.
    func supports(_ name: String) -> Bool { ready && status.features?.contains(name) == true }

    /// `acting` marks a request that changes something on the Mac.
    @discardableResult
    func send<Value: Encodable>(_ value: Value, to name: String, acting: Bool = false) -> Bool {
        guard supports(name), !acting || acceptsInput(), let link, let payload = try? JSONEncoder().encode(value),
              CompanionMessage.validFeature(name, payload) else { return false }
        link.send(.feature(name: name, payload: payload))
        return true
    }

    let screenCover = ScreenCoverModel()
    let microphoneSetup = MicrophoneSetupModel()

    private static let audioStopFeature = "audio-stop"
    private static let focusFeature = "focus-display"
    /// The display that holds the Mac's focused window, dialogs included. nil
    /// when the Mac does not say, for example in a password manager.
    @Published private(set) var focusedDisplay: UInt32?
    var reportsFocusedDisplay: Bool { supports(Self.focusFeature) && status.accessibility }

    /// The Mac looks only while this is on.
    var wantsFocusedDisplay = false {
        didSet {
            guard wantsFocusedDisplay != oldValue else { return }
            if !wantsFocusedDisplay { focusedDisplay = nil }
            send(["enabled": wantsFocusedDisplay], to: Self.focusFeature)
        }
    }

    private func detachFeatures() {
        for handler in features.values { handler(nil) }
    }

    /// What the paired Mac says about the certificate on the video connection.
    var onIdentity: ((_ verdict: HostIdentity.Verdict, _ fingerprint: String) -> Void)?
    var onForget: (() -> Void)?
    /// The Mac was asked to change the temporary display, which restarts its
    /// stream within so many seconds. Nil when it refused.
    var onRestart: ((_ limit: TimeInterval?) -> Void)?
    var verifiedHosts = VerifiedHosts.shared
    private var verifying: Task<Void, Never>?
    private var answering: Task<Void, Never>?
    private var failures = 0
    private var denials = 0
    private var denied = false

    /// A pairing key, or a past verification whose key has since gone.
    func requiresIdentity(_ address: String?) -> Bool {
        guard let address else { return false }
        let account = CompanionKey.viewerAccount(address: address)
        return verifiedHosts.contains(account) || CompanionKey.load(account: account) != nil
    }

    /// One bounded check. The silent retries behind it may still succeed later.
    private func beginCheck() {
        failures = 0
        denials = 0
        verifying?.cancel()
        verifying = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            self?.conclude(.unreachable(.link))
        }
    }

    private func conclude(_ verdict: HostIdentity.Verdict) {
        guard let fingerprint else { return }
        verifying?.cancel()
        if verdict == .verified, let address {
            verifiedHosts.insert(CompanionKey.viewerAccount(address: address))
        }
        onIdentity?(verdict, fingerprint)
    }

    func verifyAgain() {
        guard let fingerprint else { return }
        retries = 0
        onIdentity?(.checking, fingerprint)
        beginCheck()
        retryNow()
    }

    /// Another viewer has the link, or its place is kept. Returning true keeps
    /// this link open to wait on it. See Handoff.
    var onBusy: (_ answer: HostIdentityAnswer) -> Bool = { _ in false }
    /// The Mac's packets while waiting. Nil once that link is gone.
    var onWaiting: (Data?) -> Void = { _ in }
    private var waiting = false

    /// What a device's proof is bound to.
    var proofContext: (stream: String, session: Data)? {
        guard let fingerprint, let session = link?.sessionSecret else { return nil }
        return (fingerprint, session)
    }

    @discardableResult
    func sendWaiting<Value: Encodable>(_ value: Value, to name: String) -> Bool {
        guard waiting, let link, link.ready, let payload = try? JSONEncoder().encode(value) else { return false }
        link.send(.feature(name: name, payload: payload))
        return true
    }

    /// The Mac let this waiting viewer in. Attach on the same link.
    func enter() {
        guard waiting else { return }
        waiting = false
        state = .connecting
        requestAttachment()
    }

    func stopWaiting() {
        guard waiting else { return }
        waiting = false
        link?.close()
    }

    /// The Mac gave the link to another viewer. Stay off it until the person
    /// asks again, and let no offer to resume sound outlive it.
    func standDown() {
        let old = link
        link = nil
        waiting = false
        old?.close()
        for work in [retry, attachmentCheck, answering, verifying, resizeWork] { work?.cancel() }
        answering = nil
        clearMedia()
        dismissResume()
        clearContext()
        state = .busy
        detachFeatures()
    }

    /// `nil` when the Mac stayed silent or hung up. One that predates this
    /// question closes the link by itself soon after `busy`.
    private func concludeWhileBusy(_ answer: HostIdentityAnswer?) {
        guard state == .busy, answering != nil else { return }
        answering?.cancel()
        answering = nil
        if let answer, answer.matches, answer.fingerprint == fingerprint {
            waiting = true
            if onBusy(answer) { conclude(.verified); return }
            waiting = false
        }
        link?.close()
        guard let answer, CompanionMessage.validFingerprint(answer.fingerprint) else {
            conclude(.unreachable(.busy))
            // The other viewer may leave at any time, so keep asking.
            retryQuietly(after: 5)
            return
        }
        if answer.matches && answer.fingerprint == fingerprint {
            conclude(.verified)
            return
        }
        // The Mac may have just restarted its stream. Ask as patiently as an
        // attached viewer does before calling it another Mac.
        denials += 1
        guard denials < 3 else { conclude(.mismatch); return }
        retryQuietly(after: 2)
    }

    private func retryQuietly(after seconds: Int) {
        retry?.cancel()
        retry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            self?.retryNow()
        }
    }

    private var audio = ViewerAudio()
    private var openingMicrophone: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var retries = 0
    /// Set while something can't settle without the link. "Busy" may then be
    /// the Mac still holding this viewer's own dead link, so it isn't final.
    var keepsRetrying: () -> Bool = { false }
    private var attachmentCheck: Task<Void, Never>?
    private var resizeWork: Task<Void, Never>?
    /// The shape the Mac's temporary display has, or is changing to.
    @Published private(set) var appliedRequest: AdaptiveRequest?
    private var replacedRequest: AdaptiveRequest?
    private var displayChanged: ContinuousClock.Instant?
    private var issueTimer: Task<Void, Never>?
    var ready: Bool { state == .ready }
    /// False once a first attempt has failed, until the Mac does answer.
    var reachable: Bool { ready || resizing || state == .connecting && retries == 0 }
    /// Pairing is per address, so this also tells two paired Macs apart.
    var peerAddress: String? { address }

    /// The Mac's owner turned off remote input. The Mac enforces it; this only
    /// keeps the controls from pretending otherwise.
    @Published private(set) var viewOnly = false

    init() {
        onFeature("view-only") { [weak self] payload in
            let notice = payload.flatMap { try? JSONDecoder().decode([String: Bool].self, from: $0) }
            let blocked = notice?["blocked"] == true
            guard let self, blocked != self.viewOnly else { return }
            self.viewOnly = blocked
            if blocked, self.sharingMicrophone { self.setMicrophone(false, useAsDefault: false) }
        }
        screenCover.bind(to: self)
        microphoneSetup.bind(to: self)
        audio.onInterruption = { [weak self] reason in
            guard let self else { return }
            let microphoneOnly = self.sharingMicrophone && !self.listening
            self.stopMedia(because: reason)
            if microphoneOnly { self.show(String(localized: "Audio was interrupted. Tap to start it again.")) }
        }
        onFeature(Self.focusFeature) { [weak self] payload in
            let report = payload.flatMap { try? JSONDecoder().decode([String: UInt32].self, from: $0) }
            self?.focusedDisplay = report?["display"]
        }
        onFeature(Self.audioStopFeature) { [weak self] payload in
            let report = payload.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }
            if let share = report?["stopped"] { self?.stoppedOnMac(share); return }
            self?.macStop = report.map { AudioStop(mac: $0["reason"]) }
        }
    }

    /// Wait for a concrete streaming endpoint. No Bonjour TXT field, title
    /// or manual host name is a substitute for the presented leaf.
    func attach(address: String?, fingerprint: String?) {
        guard let address else { stop(keepingResume: true); return }
        if self.address != address { stop(keepingResume: true) }
        self.address = address
        let account = CompanionKey.viewerAccount(address: address)
        guard let key = CompanionKey.load(account: account) else {
            stop()
            guard verifiedHosts.contains(account) else { return }
            self.address = address
            self.fingerprint = fingerprint
            state = .offline
            conclude(.unreachable(.pairingMissing))
            return
        }
        guard let fingerprint, CompanionMessage.validFingerprint(fingerprint) else {
            stop(keepingResume: true)
            state = .missingCertificate
            return
        }
        if ready || waiting, self.fingerprint == fingerprint { return }
        // A replacement leaf can arrive before the old connection reports
        // a disconnect. Stop local capture and discard the old app context
        // even when the normal pause callback was skipped.
        if let previous = self.fingerprint, previous != fingerprint { pause() }
        let asking = self.fingerprint == nil
        self.fingerprint = fingerprint
        if asking { beginCheck() }
        retry?.cancel()
        state = .connecting
        if let link {
            if link.ready { requestAttachment() }
            return
        }
        let connection = NWConnection(host: .init(address), port: CompanionLink.port,
                                      using: CompanionLink.parameters(key: key))
        let channel = CompanionLink(connection)
        link = channel
        channel.onReady = { [weak self] in self?.requestAttachment() }
        channel.onMessage = { [weak self] packet in self?.receive(packet) }
        channel.onClose = { [weak self, weak channel] in
            guard let self, self.link === channel else { return }
            self.link = nil
            if self.waiting { self.waiting = false; self.onWaiting(nil) }
            self.detachFeatures()
            self.remember(.unknown)
            self.clearMedia()
            self.clearContext()
            self.attachmentCheck?.cancel()
            if self.state == .busy {
                self.concludeWhileBusy(nil)
                guard self.keepsRetrying() else { return }
            } else {
                self.state = .offline
                self.failures += 1
                if self.failures >= 2 { self.conclude(.unreachable(.link)) }
            }
            self.scheduleRetry()
        }
        channel.start()
    }

    private func requestAttachment() {
        guard let fingerprint, link?.ready == true else { return }
        attachmentCheck?.cancel()
        denied = false
        link?.send(.attach(fingerprint: fingerprint))
        attachmentCheck = Task { [weak self] in
            for _ in 0..<5 {
                do { try await Task.sleep(for: .milliseconds(850)) } catch { return }
                guard let self, self.state == .connecting, self.fingerprint == fingerprint else { return }
                self.denied = false
                self.link?.send(.attach(fingerprint: fingerprint))
            }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard let self, self.state == .connecting else { return }
            if self.denied { self.conclude(.mismatch) }
            self.link?.close()
        }
    }

    private func scheduleRetry() {
        guard fingerprint != nil,
              let delay = Self.retryDelay(after: retries, persistent: keepsRetrying()) else { return }
        retries += 1
        retryQuietly(after: delay)
    }

    /// Seconds. Four tries, then every eight seconds if it has to keep going.
    static func retryDelay(after retries: Int, persistent: Bool) -> Int? {
        retries < 4 || persistent ? 1 << min(retries, 3) : nil
    }

    func retryNow() { attach(address: address, fingerprint: fingerprint) }

    /// Removes this Mac's key from its other saved addresses.
    var forgetCopies: (_ account: String) -> Void = { _ in }

    func forget() {
        guard let address else { return }
        let account = CompanionKey.viewerAccount(address: address)
        forgetCopies(account) // Needs the key that goes next.
        ViewReferenceStore.shared.forget(address: address, name: macName)
        #if os(iOS)
        MacBattery.shared.forget(address: address, name: macName)
        #endif
        if CompanionKey.remove(account: account) {
            verifiedHosts.remove(account)
            stop()
            onForget?()
        } else { show(String(localized: "Unlock your device to remove this pairing.")) }
    }

    /// Keep only the short-lived display lease through a stream restart.
    /// The Mac expires it independently when the primary connection stalls.
    func pause() {
        detachFeatures()
        if waiting { link?.close() } // The request was about this stream.
        clipboard.cancel()
        fingerprint = nil
        verifying?.cancel()
        answering?.cancel()
        retry?.cancel()
        attachmentCheck?.cancel()
        resizeWork?.cancel()
        link?.send(.pause)
        remember(.stream)
        clearMedia()
        menuPaths = []
        status = CompanionStatus(displayID: status.displayID)
        if state != .unpaired { state = .offline }
    }

    /// A deliberate end. Going to the background keeps the offer to resume.
    func stop(keepingResume: Bool = false) {
        if !keepingResume { dismissResume(); quiet = false }
        let previous = link
        link = nil
        previous?.close()
        if waiting { waiting = false; onWaiting(nil) }
        if previous != nil { detachFeatures() }
        fingerprint = nil
        verifying?.cancel()
        answering?.cancel()
        address = nil
        attachmentCheck?.cancel()
        retry?.cancel()
        issueTimer?.cancel()
        notice = nil
        retries = 0
        clearMedia()
        clearContext()
        state = .unpaired
    }

    private func clearContext() {
        clipboard.cancel()
        menuPaths = []
        status = CompanionStatus()
        appliedRequest = nil
        resizeWork?.cancel()
        resizing = false
    }

    func requestCommands() {
        guard ready else { return }
        link?.send(.listCommands)
    }

    func runMenu(path: [String], bundleID: String) {
        guard acceptsInput() else { return }
        guard ready, !bundleID.isEmpty, bundleID == status.bundleID, menuPaths.contains(path) else {
            show(String(localized: "The active app changed. Refresh the menu and try again."))
            return
        }
        link?.send(.runMenu(bundleID: bundleID, path: path))
    }

    func moveWindow(to displayID: UInt32?) {
        guard ready, status.accessibility, acceptsInput() else { return }
        link?.send(.moveWindow(displayID: displayID))
    }

    /// Rotation, the keyboard and a new desktop size all end up here. They
    /// reach the Mac only if the person chose automatic matching.
    func viewportChanged(_ request: AdaptiveRequest?, automatic: Bool) {
        resizeWork?.cancel()
        guard automatic, let request, ready, status.displayID != nil, request != appliedRequest else { return }
        resizeWork = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(1100)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.resizeNow(request)
        }
    }

    /// One call sends at most one request, and none while another is pending.
    @discardableResult
    func resizeNow(_ request: AdaptiveRequest?, starting: Bool = false) -> Bool {
        resizeWork?.cancel()
        guard let request, let link, ready, !viewOnly, !resizing, status.supportsDisplay,
              starting || status.displayID != nil, request != appliedRequest else { return false }
        replacedRequest = appliedRequest
        appliedRequest = request
        resizing = true
        displayChanged = .now
        link.send(.resize(longEdge: request.longEdge, aspect: request.aspect))
        onRestart?(8)
        return true
    }

    func offersResize(to request: AdaptiveRequest?, monitorAttached: Bool) -> Bool {
        ResizeOffer.visible(display: status.displayID, request: request, applied: appliedRequest,
                            resizing: resizing, monitorAttached: monitorAttached, ready: ready && !viewOnly)
    }

    func restoreDisplay() {
        guard ready else { return }
        resizeWork?.cancel()
        appliedRequest = nil
        resizing = true
        displayChanged = .now
        link?.send(.restore)
        onRestart?(8)
    }

    func setListening(_ enabled: Bool, quiet: Bool) {
        guard ready else { return }
        guard enabled else {
            audio.stopListening()
            AudioDesk.shared.release(.listening, by: self)
            listening = false
            updateClickMute()
            link?.send(.listen(enabled: false, quiet: false))
            return
        }
        do { try listen(quiet: quiet) }
        catch ListeningRefusal.recording { show(String(localized: "Mac audio is off while recording, so it isn’t picked up.")) }
        catch ListeningRefusal.inUse { show(String(localized: "Another app is still using audio.")) }
        catch { show(String(localized: "Couldn’t start audio playback.")) }
    }

    func setQuiet(_ enabled: Bool) {
        guard enabled != quiet else { return }
        quiet = enabled
        if listening { setListening(true, quiet: enabled) }
    }

    private func listen(quiet: Bool, avoidingSpeaker: Bool = false) throws {
        guard AudioDesk.shared.claim(.listening, by: self, stop: { [weak self] in self?.stopMedia() }) else {
            throw ListeningRefusal.recording
        }
        do { try audio.startListening(avoidingSpeaker: avoidingSpeaker) } catch {
            // Sound that already plays keeps its claim.
            if !listening { AudioDesk.shared.release(.listening, by: self) }
            throw error
        }
        listening = true
        self.quiet = quiet
        dismissResume()
        updateClickMute()
        link?.send(.listen(enabled: true, quiet: quiet))
    }

    enum ResumeProblem { case waiting, recording, inUse, failed }

    /// Sound that stopped by itself, until the person resumes or dismisses it.
    @Published private(set) var resume: ListeningResume?
    @Published private(set) var resumeProblem: ResumeProblem?
    /// Listening can stop while the microphone keeps going, so ask what is true now.
    var microphoneStopped: Bool { resume?.hadMicrophone == true && !sharingMicrophone }
    /// The one Quiet on Mac choice of this session, for the switch and Resume.
    @Published private(set) var quiet = false
    private var macStop: AudioStop?

    /// Several things can end one session at once. The first is the cause.
    private func remember(_ reason: AudioStop) {
        guard listening, resume == nil else { return }
        // A display change restarts the stream, which also ends the picture.
        let changing = displayChanged.map { $0.duration(to: .now) < .seconds(10) } ?? false
        let cause = changing && (reason == .stream || reason == .picture) ? .display : reason
        resume = ListeningResume(reason: cause, hadMicrophone: sharingMicrophone, route: audio.lastRoute)
        UIAccessibility.post(notification: .announcement, argument: cause.message)
    }

    func dismissResume() {
        resume = nil
        resumeProblem = nil
    }

    /// Brings back sound only. Returns false when the person first has to
    /// agree to the speaker.
    func resumeListening(allowSpeaker: Bool = false) -> Bool {
        guard let saved = resume else { return true }
        guard ready else { resumeProblem = .waiting; return true }
        resumeProblem = nil
        let wanted = self.quiet, quiet = wanted && status.supportsQuiet
        let speaker = AudioRoute([(AudioRoute.builtInSpeaker, "")])
        let avoidingSpeaker = !allowSpeaker && saved.route.needsPermission(toPlayOn: speaker)
        if avoidingSpeaker, audio.route.speaker { return false }
        do { try listen(quiet: quiet, avoidingSpeaker: avoidingSpeaker) }
        catch ListeningRefusal.speaker { return false }
        catch ListeningRefusal.recording { resumeProblem = .recording; return true }
        catch ListeningRefusal.inUse { resumeProblem = .inUse; return true }
        catch { resumeProblem = .failed; return true }
        if quiet != wanted { show(String(localized: "Quiet on Mac isn’t available. Sound also plays on the Mac.")) }
        return true
    }

    func setMicrophone(_ enabled: Bool, useAsDefault: Bool) {
        guard ready else { return }
        openingMicrophone?.cancel()
        // Claim before the permission prompt, so a recording can't slip in.
        if !enabled { AudioDesk.shared.release(.microphone, by: self) }
        else if !AudioDesk.shared.claim(.microphone, by: self, stop: { [weak self] in self?.stopMedia() }) {
            show(String(localized: "Stop recording or dictating before you share the microphone."))
            return
        }
        sharingMicrophone = enabled
        updateClickMute()
        guard enabled else {
            audio.stopMicrophone()
            link?.send(.microphone(enabled: false, useAsDefault: false))
            return
        }
        openingMicrophone = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            do {
                try await self.audio.startMicrophone { [weak self] bytes in
                    guard let self, self.ready, self.sharingMicrophone, self.status.microphone else { return }
                    self.link?.send(.pcm(bytes))
                }
                guard !Task.isCancelled, self.ready, self.sharingMicrophone else { return }
                self.link?.send(.microphone(enabled: true, useAsDefault: useAsDefault))
            } catch {
                guard !Task.isCancelled else { return }
                self.setMicrophone(false, useAsDefault: false)
                self.show(String(localized: "Check microphone access and return to the viewer to try again."))
            }
        }
    }

    func stopMedia() {
        if listening { link?.send(.listen(enabled: false, quiet: false)) }
        if sharingMicrophone { link?.send(.microphone(enabled: false, useAsDefault: false)) }
        clearMedia()
    }

    func stopMedia(because reason: AudioStop) {
        remember(reason)
        stopMedia()
    }

    /// Choosing another display leaves a short gap in the picture, not in the
    /// stream. Keep media through it, but never for long without a picture.
    func pictureStopped(streaming: Bool, choosingDisplay: Bool) {
        guard listening || sharingMicrophone else { return }
        guard streaming, choosingDisplay else { stopMedia(because: streaming ? .picture : .stream); return }
        pictureGap?.cancel()
        pictureGap = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.stopMedia(because: .picture)
        }
    }

    func pictureReturned() { pictureGap?.cancel() }
    private var pictureGap: Task<Void, Never>?

    private func clearMedia() {
        pictureGap?.cancel()
        openingMicrophone?.cancel()
        openingMicrophone = nil
        audio.stop()
        AudioDesk.shared.release(.microphone, by: self)
        AudioDesk.shared.release(.listening, by: self)
        sharingMicrophone = false
        listening = false
        updateClickMute()
    }

    private func updateClickMute() {
        KeyClicks.shared.isMuted = sharingMicrophone || listening
    }

    private func receive(_ message: CompanionMessage) {
        guard fingerprint != nil else { return }
        switch message {
        case .status(let value):
            guard value.streamFingerprint == fingerprint else { return }
            attachmentCheck?.cancel()
            retries = 0
            if value.bundleID != status.bundleID { menuPaths = [] }
            // A status sent just before a start arrives still says no display.
            if value.displayID == nil, !ready || !resizing || status.displayID != nil { appliedRequest = nil }
            // The display is ready. The restart follows at once.
            if resizing { onRestart?(2) }
            resizing = false
            status = value
            let attached = state != .ready
            state = .ready
            conclude(.verified)
            // Only a Mac that lists features can decode this.
            if attached, value.features != nil {
                link?.send(.feature(name: CompanionMessage.featureHello, payload: Data()))
            }
            if attached, wantsFocusedDisplay { send(["enabled": true], to: Self.focusFeature) }
            if resumeProblem == .waiting { resumeProblem = nil }
        case .clipboard, .clipboardReceipt:
            if ready { clipboard.process(message, over: link) }
        case .commands(let bundleID, let paths):
            if ready, bundleID == status.bundleID { menuPaths = paths }
        case .pcm(let data):
            if ready, listening { audio.play(data) }
        case .feature(HostIdentityAnswer.feature, let payload) where state == .busy:
            concludeWhileBusy(try? JSONDecoder().decode(HostIdentityAnswer.self, from: payload))
        case .feature(_, let payload) where waiting: onWaiting(payload)
        case .feature(let name, let payload):
            if ready { features[name]?(payload) }
        case .issue(let issue): handle(issue)
        default: break
        }
    }

    /// Someone stopped it from the Mac's menu. The Mac says so itself, because
    /// its status also goes off and on while our own request restarts audio.
    private func stoppedOnMac(_ share: String) {
        if share == "listening", listening {
            setListening(false, quiet: false)
            show(String(localized: "Mac audio was turned off on the Mac."))
        }
        if share == "microphone", sharingMicrophone {
            setMicrophone(false, useAsDefault: false)
            show(String(localized: "The microphone was turned off on the Mac."))
        }
    }

    private func handle(_ issue: CompanionIssue) {
        switch issue {
        case .differentStream: denied = true // Retry while the Mac reads the fresh certificate.
        case .busy:
            guard state != .busy else { return }
            state = .busy
            attachmentCheck?.cancel()
            failures = 0 // The paired link itself works.
            // Starting over would ask a Mac that another viewer uses every second.
            if !keepsRetrying() { retries = 0 }
            // It still says whose certificate this is. No controls follow.
            answering?.cancel()
            answering = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                self?.concludeWhileBusy(nil)
            }
        case .commandUnavailable:
            show(String(localized: "That menu item is no longer available."))
            requestCommands()
        case .windowUnavailable:
            show(String(localized: "Can’t move the focused window. Check the display and app."))
        case .displayUnavailable:
            resizing = false
            appliedRequest = replacedRequest
            displayChanged = nil
            show(String(localized: "The Mac couldn’t create the temporary display."))
            onRestart?(nil)
        case .audioUnavailable:
            // Hosts before audio-stop use this for every failure, so without
            // a report there is no reason to blame a permission.
            remember(macStop ?? .unknown)
            macStop = nil
            setListening(false, quiet: false)
        case .microphoneUnavailable:
            setMicrophone(false, useAsDefault: false)
            show(String(localized: "Check the FastPort Microphone driver on your Mac."))
        case .permissionRequired:
            show(String(localized: "Grant Accessibility permission to FastPort Host on the Mac."))
        }
    }

    func show(_ text: String) {
        notice = text
        UIAccessibility.post(notification: .announcement, argument: text)
        expireNotice()
    }

    /// The hold card hides notices. One that is up or arrives meanwhile gets its time afterwards.
    var keepsNotice = false {
        didSet { if keepsNotice != oldValue, notice != nil { expireNotice() } }
    }

    private func expireNotice() {
        issueTimer?.cancel()
        guard !keepsNotice else { return }
        issueTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            self?.notice = nil
        }
    }
}
#endif
