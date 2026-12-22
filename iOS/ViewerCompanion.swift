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

    func sendText(_ text: String, completion: @escaping (Bool) -> Void) {
        clipboard.send(text, over: ready ? link : nil, completion: completion)
    }

    /// Handlers for optional capabilities, by name. `payload` is nil when the
    /// attachment ends for any reason, so drop pending work and state there.
    private var features: [String: (_ payload: Data?) -> Void] = [:]

    func onFeature(_ name: String, _ handler: ((_ payload: Data?) -> Void)?) { features[name] = handler }

    /// The Mac lists what it accepts. An older host closes the link on an
    /// unknown packet, so never send a name it did not advertise.
    func supports(_ name: String) -> Bool { ready && status.features?.contains(name) == true }

    @discardableResult
    func send<Value: Encodable>(_ value: Value, to name: String) -> Bool {
        guard supports(name), let link, let payload = try? JSONEncoder().encode(value),
              CompanionMessage.validFeature(name, payload) else { return false }
        link.send(.feature(name: name, payload: payload))
        return true
    }

    private func detachFeatures() {
        for handler in features.values { handler(nil) }
    }

    private var audio = ViewerAudio()
    private var openingMicrophone: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var retries = 0
    private var attachmentCheck: Task<Void, Never>?
    private var resizeWork: Task<Void, Never>?
    private var lastRequest: AdaptiveRequest?
    private var issueTimer: Task<Void, Never>?
    var ready: Bool { state == .ready }

    init() {
        audio.onInterruption = { [weak self] _ in
            self?.stopMedia()
            self?.show(String(localized: "Audio was interrupted. Tap to start it again."))
        }
    }

    /// Wait for a concrete streaming endpoint. No Bonjour TXT field, title
    /// or manual host name is a substitute for the presented leaf.
    func attach(address: String?, fingerprint: String?) {
        guard let address else { stop(); return }
        if self.address != address { stop() }
        self.address = address
        guard let key = CompanionKey.load(account: CompanionKey.viewerAccount(address: address)) else {
            stop()
            return
        }
        guard let fingerprint, CompanionMessage.validFingerprint(fingerprint) else {
            stop()
            state = .missingCertificate
            return
        }
        if ready, self.fingerprint == fingerprint { return }
        // A replacement leaf can arrive before the old connection reports
        // a disconnect. Stop local capture and discard the old app context
        // even when the normal pause callback was skipped.
        if let previous = self.fingerprint, previous != fingerprint { pause() }
        self.fingerprint = fingerprint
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
            self.detachFeatures()
            self.clearMedia()
            self.clearContext()
            self.attachmentCheck?.cancel()
            guard self.state != .busy else { return }
            self.state = .offline
            self.scheduleRetry()
        }
        channel.start()
    }

    private func requestAttachment() {
        guard let fingerprint, link?.ready == true else { return }
        attachmentCheck?.cancel()
        link?.send(.attach(fingerprint: fingerprint))
        attachmentCheck = Task { [weak self] in
            for _ in 0..<5 {
                do { try await Task.sleep(for: .milliseconds(850)) } catch { return }
                guard let self, self.state == .connecting, self.fingerprint == fingerprint else { return }
                self.link?.send(.attach(fingerprint: fingerprint))
            }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            if self?.state == .connecting { self?.link?.close() }
        }
    }

    private func scheduleRetry() {
        guard fingerprint != nil, retries < 4 else { return }
        let delay = 1 << retries
        retries += 1
        retry?.cancel()
        retry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.retryNow()
        }
    }

    func retryNow() { attach(address: address, fingerprint: fingerprint) }

    func forget() {
        guard let address else { return }
        ViewReferenceStore.shared.forget(address: address, name: macName)
        if CompanionKey.remove(account: CompanionKey.viewerAccount(address: address)) { stop() }
        else { show(String(localized: "Unlock your device to remove this pairing.")) }
    }

    /// Keep only the short-lived display lease through a stream restart.
    /// The Mac expires it independently when the primary connection stalls.
    func pause() {
        detachFeatures()
        clipboard.cancel()
        fingerprint = nil
        retry?.cancel()
        attachmentCheck?.cancel()
        resizeWork?.cancel()
        link?.send(.pause)
        clearMedia()
        menuPaths = []
        status = CompanionStatus(displayID: status.displayID)
        if state != .unpaired { state = .offline }
    }

    func stop() {
        let previous = link
        link = nil
        previous?.close()
        if previous != nil { detachFeatures() }
        fingerprint = nil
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
        lastRequest = nil
        resizeWork?.cancel()
        resizing = false
    }

    func requestCommands() {
        guard ready else { return }
        link?.send(.listCommands)
    }

    func runMenu(path: [String], bundleID: String) {
        guard ready, !bundleID.isEmpty, bundleID == status.bundleID, menuPaths.contains(path) else {
            show(String(localized: "The active app changed. Refresh the menu and try again."))
            return
        }
        link?.send(.runMenu(bundleID: bundleID, path: path))
    }

    func moveWindow(to displayID: UInt32?) {
        guard ready, status.accessibility else { return }
        link?.send(.moveWindow(displayID: displayID))
    }

    func resize(_ request: AdaptiveRequest?, starting: Bool = false) {
        resizeWork?.cancel()
        guard let request, ready, status.supportsDisplay, starting || status.displayID != nil,
              request != lastRequest else { return }
        resizeWork = Task { [weak self] in
            if !starting {
                do { try await Task.sleep(for: .milliseconds(1100)) } catch { return }
            }
            guard let self, !Task.isCancelled, self.ready else { return }
            self.resizing = true
            self.lastRequest = request
            self.link?.send(.resize(longEdge: request.longEdge, aspect: request.aspect))
        }
    }

    func restoreDisplay() {
        guard ready else { return }
        resizeWork?.cancel()
        lastRequest = nil
        resizing = true
        link?.send(.restore)
    }

    func setListening(_ enabled: Bool, quiet: Bool) {
        guard ready else { return }
        if enabled {
            guard AudioDesk.shared.claim(.listening, by: self, stop: { [weak self] in self?.stopMedia() }) else {
                show(String(localized: "Mac audio is off while recording, so it isn’t picked up."))
                return
            }
            do { try audio.startListening() }
            catch {
                AudioDesk.shared.release(.listening, by: self)
                show(String(localized: "Couldn’t start audio playback."))
                return
            }
        } else {
            audio.stopListening()
            AudioDesk.shared.release(.listening, by: self)
        }
        listening = enabled
        updateClickMute()
        link?.send(.listen(enabled: enabled, quiet: enabled && quiet))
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

    private func clearMedia() {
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
            if value.displayID == nil { lastRequest = nil }
            resizing = false
            status = value
            state = .ready
        case .clipboard, .clipboardReceipt:
            if ready { clipboard.process(message, over: link) }
        case .commands(let bundleID, let paths):
            if ready, bundleID == status.bundleID { menuPaths = paths }
        case .pcm(let data):
            if ready, listening { audio.play(data) }
        case .feature(let name, let payload):
            if ready { features[name]?(payload) }
        case .issue(let issue): handle(issue)
        default: break
        }
    }

    private func handle(_ issue: CompanionIssue) {
        switch issue {
        case .differentStream: break // Retry while the Mac reads the fresh certificate.
        case .busy:
            state = .busy
            link?.close()
        case .commandUnavailable:
            show(String(localized: "That menu item is no longer available."))
            requestCommands()
        case .windowUnavailable:
            show(String(localized: "Can’t move the focused window. Check the display and app."))
        case .displayUnavailable:
            resizing = false
            lastRequest = nil
            show(String(localized: "The Mac couldn’t create the temporary display."))
        case .audioUnavailable:
            setListening(false, quiet: false)
            show(String(localized: "Check System Audio Recording permission on your Mac."))
        case .microphoneUnavailable:
            setMicrophone(false, useAsDefault: false)
            show(String(localized: "Check the FastPort Microphone driver on your Mac."))
        case .permissionRequired:
            show(String(localized: "Grant Accessibility permission to FastPort Host on the Mac."))
        }
    }

    private func show(_ text: String) {
        notice = text
        UIAccessibility.post(notification: .announcement, argument: text)
        issueTimer?.cancel()
        issueTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            self?.notice = nil
        }
    }
}
#endif
