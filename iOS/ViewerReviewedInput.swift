import Combine
import Foundation

/// Asks the paired Mac to check and type a reviewed draft, and keeps the one
/// draft whose delivery isn't settled. The Mac decides. This only shows it.
@MainActor
final class ViewerReviewedInput: ObservableObject {
    struct Target: Equatable {
        let token: UUID
        let epoch: UUID
        let binding: Int?
        let label: String
    }

    enum Destination: Equatable {
        case none, checking
        /// Shown, but it needs a tap before anything can be typed there.
        case proposed(Target)
        case bound(Target)
        case refused(ReviewedInput.Refusal)
        case noAnswer
    }

    @Published private(set) var destination = Destination.none
    @Published private(set) var pending = PendingSubmission()
    private weak var companion: ViewerCompanion?
    private let patience: Duration
    private var asked: (id: UUID, accept: Bool, unchecked: Bool, reply: ((Destination) -> Void)?)?
    @Published private var waiting: (id: UUID, done: (PendingSubmission.State) -> Void)?
    private var timer: Task<Void, Never>?
    private var watching: AnyCancellable?
    private var wasSupported = false

    /// A lost link must not quietly turn a checked send into an unchecked one.
    enum Path: Equatable {
        case checked
        /// The paired link is still being set up.
        case waiting
        /// This Mac checked earlier in the session but can't be asked now. The
        /// companion keeps retrying for as long as this lasts.
        case lost
        /// Unpaired, or a host without this feature. Labelled as such.
        case unchecked
    }

    var path: Path {
        guard let companion else { return .unchecked }
        if supported { return .checked }
        switch companion.state {
        case .connecting: return wasSupported ? .lost : .waiting // A retry doesn't change the choices.
        case .offline, .busy, .missingCertificate: return wasSupported ? .lost : .unchecked
        case .ready, .unpaired: return .unchecked
        }
    }

    /// The Mac checks every send. False for an unpaired viewer or an older host.
    var supported: Bool { companion?.supports(ReviewedInput.feature) == true }
    var sending: Bool { waiting != nil }
    /// A draft goes out unchecked if the Mac's next answer allows it.
    var lookingBeforeUnchecked: Bool { asked?.unchecked == true }

    init(patience: Duration = .seconds(10)) { self.patience = patience }

    func use(_ companion: ViewerCompanion) {
        guard self.companion !== companion else { return }
        self.companion = companion
        companion.onFeature(ReviewedInput.feature) { [weak self] payload in
            guard let payload else { self?.detached(); return }
            if let reply = try? JSONDecoder().decode(ReviewedInput.Reply.self, from: payload) { self?.receive(reply) }
        }
        companion.keepsRetrying = { [weak self] in self?.wasSupported == true }
        // $state fires just before the value changes, so ask on the next turn.
        watching = companion.$state.removeDuplicates().sink { [weak self] state in
            if state == .ready { Task { @MainActor in self?.attached() } }
        }
    }

    // MARK: Target

    /// `accept` is only for opening an empty or new draft. After a refusal or
    /// an interruption the person confirms the new target.
    func findTarget(accept: Bool, beforeUnchecked: Bool = false, reply: ((Destination) -> Void)? = nil) {
        let id = UUID()
        asked = (id, accept, beforeUnchecked, reply)
        destination = .checking
        guard companion?.send(ReviewedInput.Request.bind(id: id), to: ReviewedInput.feature) == true else {
            settle(.none)
            return
        }
        Task { [weak self, patience] in
            try? await Task.sleep(for: patience)
            if self?.asked?.id == id { self?.settle(.noAnswer) }
        }
    }

    func useProposedTarget() {
        if case .proposed(let target) = destination { destination = .bound(target) }
    }

    func dropTarget() {
        asked = nil
        destination = .none
    }

    /// The sheet is closing. A late answer must not send its draft.
    func cancelUnchecked() {
        if lookingBeforeUnchecked { dropTarget() }
    }

    private func settle(_ value: Destination) {
        let reply = asked?.reply
        asked = nil
        destination = value
        reply?(value)
    }

    // MARK: Sending

    /// `done` runs once: with the Mac's answer, or with `.unknown`. Returns
    /// false, without calling it, when nothing was sent. The target then stays.
    @discardableResult
    func send(_ text: String, returnKey: Bool, done: @escaping (PendingSubmission.State) -> Void) -> Bool {
        guard waiting == nil, case .bound(let target) = destination, let host = companion?.peerAddress,
              companion?.acceptsInput() == true else { return false }
        let id = UUID()
        destination = .none
        let request = ReviewedInput.Request.send(id: id, token: target.token, binding: target.binding, text: text,
                                                 returnKey: returnKey)
        guard companion?.send(request, to: ReviewedInput.feature) == true else {
            done(.notReceived)
            return true
        }
        pending.sent(id: id, host: host, epoch: target.epoch, binding: target.binding, text: text, returnKey: returnKey)
        waiting = (id, done)
        timer = Task { [weak self, patience] in
            do { try await Task.sleep(for: patience) } catch { return }
            self?.pending.timedOut(id)
            self?.finish()
        }
        return true
    }

    /// Text that went out on the older path, where no answer will come.
    func sentUnchecked(_ text: String, returnKey: Bool) {
        pending.sent(id: UUID(), host: "", epoch: nil, binding: nil, text: text, returnKey: returnKey)
    }

    func hostReplied() {
        if pending.item != nil { pending.hostReplied() }
    }

    /// The video link carries the older path, so its loss leaves that unknown.
    func streamLost() { pending.detached(); finish() }

    func discard() { pending.clear() }

    /// The stream view closed or the viewer locked. Keep no text.
    func sessionEnded() {
        asked = nil
        waiting = nil
        timer?.cancel()
        pending.clear()
        destination = .none
        wasSupported = false
    }

    private func finish() {
        guard let waiting, let state = pending.item?.state, state != .sending else { return }
        self.waiting = nil
        timer?.cancel()
        waiting.done(state)
    }

    // MARK: Link

    private func attached() {
        if supported { wasSupported = true }
        guard supported, let companion, let host = companion.peerAddress,
              let question = pending.question(host: host) else { return }
        companion.send(question, to: ReviewedInput.feature)
    }

    private func detached() {
        if asked != nil { settle(.none) } else { destination = .none }
        if pending.item?.epoch != nil { pending.detached() }
        finish()
    }

    private func receive(_ reply: ReviewedInput.Reply) {
        switch reply {
        case .target(let id, let epoch, let token, let app, let window, let refusal, let binding):
            guard let asked, asked.id == id else { return }
            guard let token else {
                settle(.refused(refusal ?? .unsupported))
                return
            }
            let name = window.isEmpty ? app : "\(app): \(window)"
            let target = Target(token: token, epoch: epoch, binding: binding, label: String(name.prefix(80)))
            settle(asked.accept ? .bound(target) : .proposed(target))
        case .result(let id, let epoch, let result):
            pending.result(id, epoch: epoch, result)
            finish()
        case .noRecord(let id, let epoch, let complete):
            pending.noRecord(id, epoch: epoch, complete: complete)
        }
    }
}

extension ReviewedInput.Refusal {
    var message: String {
        switch self {
        case .changed: String(localized: "The destination changed. Your draft is still here.")
        case .targetLost: String(localized: "That window is no longer available. Your draft is still here.")
        case .secure: String(localized: "FastPort doesn’t type into password fields.")
        case .unsupported: String(localized: "The Mac can’t find a text field it can check.")
        case .permission: String(localized: "Grant Accessibility permission to FastPort Host on the Mac.")
        case .unverified: String(localized: "The Mac couldn’t check the destination. Your draft is still here.")
        case .busy: String(localized: "The Mac is still typing an earlier draft. Try again in a moment.")
        case .invalidText: String(localized: "The Mac can’t type this text. Use Copy to Mac instead.")
        }
    }
}

extension ReviewedInput.Result {
    /// `direct` means the answer came straight back. A recovered answer can't
    /// say why Return was held, because a lost link also holds it.
    func message(direct: Bool) -> String {
        switch outcome {
        case .typed: String(localized: "Typed on the Mac.")
        case .typedWithReturn: String(localized: "Typed. Return sent.")
        case .typedNoReturn:
            direct ? String(localized: "Typed, but Return was not sent because the destination changed.")
                : String(localized: "Typed. Return was not sent.")
        case .stopped:
            String(localized: "The Mac stopped after \(typed) of \(total) characters. Check the Mac before sending again.")
        case .refused(let refusal): refusal.message
        }
    }
}

extension PendingSubmission.State {
    /// Nil while there is nothing to report.
    var message: String? {
        switch self {
        case .sending: nil
        case .known(let result): result.message(direct: false)
        case .notReceived: String(localized: "The Mac did not receive this draft.")
        case .unknown: String(localized: "Check the Mac before sending this again.")
        }
    }

    /// One sentence for a line of text or VoiceOver, with the title included.
    var summary: String? {
        guard self == .unknown, let message else { return message }
        return String(localized: "Delivery unknown") + ". " + message
    }
}
