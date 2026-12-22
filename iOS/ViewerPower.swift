import SwiftUI

/// Asks the paired Mac to lock or sleep, once per confirmation. The Mac decides.
/// Nothing here repeats a request.
@MainActor
final class ViewerPower: ObservableObject {
    enum Outcome: Equatable { case asking, requested, confirmed, failed, refused, tooSoon, notSent, stale, viewOnly, noAnswer }

    struct Report: Equatable {
        let action: PowerAction
        let outcome: Outcome
    }

    @Published private(set) var allowed: [PowerAction] = []
    @Published private(set) var report: Report?
    /// The same words over the picture, for a while.
    @Published private(set) var banner: String?
    /// The stream ended because the Mac went to sleep as asked.
    @Published private(set) var slept = false

    private weak var companion: ViewerCompanion?
    private let patience: Duration
    private let sleepLimit: Duration
    @Published private var current: (id: UUID, action: PowerAction, ran: Bool)?
    private var sleepUntil: ContinuousClock.Instant?
    private var timer: Task<Void, Never>?
    private var hiding: Task<Void, Never>?

    var busy: Bool { current != nil }
    /// The answer stays readable where the request was made, also after the link
    /// or the last consent is gone.
    var hasSection: Bool { !allowed.isEmpty || report != nil }

    /// A Mac reports after 35 seconds that it stayed awake.
    init(patience: Duration = .seconds(5), sleepLimit: Duration = .seconds(45)) {
        (self.patience, self.sleepLimit) = (patience, sleepLimit)
    }

    func use(_ companion: ViewerCompanion) {
        guard self.companion !== companion else { return }
        self.companion = companion
        companion.onFeature(PowerWire.feature) { [weak self] payload in
            guard let payload else { self?.detached(); return }
            if let reply = try? JSONDecoder().decode(PowerWire.Reply.self, from: payload) { self?.receive(reply) }
        }
    }

    /// The Mac may have gained or lost Accessibility since it last said.
    func refresh() { companion?.send(PowerWire.Request.list, to: PowerWire.feature) }

    func perform(_ action: PowerAction) {
        guard current == nil, allowed.contains(action), let companion else { return }
        if let reason = refusal(companion) { show(action, reason); return }
        let id = UUID()
        current = (id, action, false)
        show(action, .asking)
        guard companion.send(PowerWire.Request.ask(id: id, action: action), to: PowerWire.feature) else {
            finish(.notSent)
            return
        }
        expect(id, within: patience, else: .notSent)
    }

    /// View only refuses input as well, but trying again can't help then.
    private func refusal(_ companion: ViewerCompanion) -> Outcome? {
        if companion.viewOnly { return .viewOnly }
        return companion.acceptsInput() ? nil : .stale
    }

    /// Returns true if this loss is the sleep that was asked for.
    func streamLost() -> Bool {
        guard let until = sleepUntil, .now < until else { return false }
        sleepUntil = nil
        current = nil
        report = nil
        banner = nil
        slept = true
        UIAccessibility.post(notification: .announcement, argument: String(localized: "The Mac was asked to sleep."))
        return true
    }

    func streamStarted() { slept = false }

    private func receive(_ reply: PowerWire.Reply) {
        switch reply {
        case .allowed(let names):
            allowed = names.compactMap(PowerAction.init)
        case .ticket(let id, let ticket):
            // A ticket that comes after `patience` finds nobody waiting.
            guard let current, current.id == id, !current.ran, let companion else { return }
            if let reason = refusal(companion) { finish(reason); return }
            guard companion.send(PowerWire.Request.run(id: id, ticket: ticket), to: PowerWire.feature) else {
                finish(.notSent)
                return
            }
            self.current?.ran = true
            expect(id, within: patience, else: .noAnswer)
        case .state(let id, let state):
            guard let current, current.id == id else { return }
            switch state {
            case .requested:
                show(current.action, .requested)
                if current.action == .sleep { sleepUntil = .now.advanced(by: sleepLimit) }
                expect(id, within: current.action == .sleep ? sleepLimit : patience, else: .noAnswer)
            case .confirmed: finish(.confirmed)
            case .failed: finish(.failed)
            case .refused: finish(.refused)
            case .tooSoon: finish(.tooSoon)
            case .expired: finish(.notSent)
            }
        }
    }

    private func detached() {
        allowed = []
        guard let current else { return }
        // Going to sleep ends the link too. The stream's end settles it, or the
        // time limit does.
        if sleepUntil == nil { finish(current.ran ? .noAnswer : .notSent) }
    }

    private func expect(_ id: UUID, within limit: Duration, else outcome: Outcome) {
        timer?.cancel()
        timer = Task { [weak self] in
            do { try await Task.sleep(for: limit) } catch { return }
            guard let self, current?.id == id else { return }
            // A Mac that just went to View only ignores the request.
            finish(outcome == .notSent && companion?.viewOnly == true ? .viewOnly : outcome)
        }
    }

    private func finish(_ outcome: Outcome) {
        guard let current else { return }
        timer?.cancel()
        self.current = nil
        sleepUntil = nil
        show(current.action, outcome)
    }

    private func show(_ action: PowerAction, _ outcome: Outcome) {
        report = Report(action: action, outcome: outcome)
        hiding?.cancel()
        guard outcome != .asking, let text = report?.message else { banner = nil; return }
        banner = text
        UIAccessibility.post(notification: .announcement, argument: text)
        hiding = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            self?.banner = nil
            // Someone may unlock the Mac or end View only, so don't keep saying
            // so. A problem stays until the next request.
            if outcome == .confirmed || outcome == .viewOnly { self?.report = nil }
        }
    }
}

extension ViewerPower.Report {
    var message: String {
        switch (outcome, action) {
        case (.asking, _): String(localized: "Asking the Mac…")
        case (.requested, .lock): String(localized: "Lock requested")
        case (.requested, .sleep), (.confirmed, .sleep): String(localized: "Sleep requested")
        case (.confirmed, .lock): String(localized: "Mac locked")
        case (.failed, .lock), (.noAnswer, .lock):
            String(localized: "The Mac didn’t confirm it locked. Check it before you leave.")
        case (.failed, .sleep): String(localized: "The Mac stayed awake.")
        case (.noAnswer, .sleep): String(localized: "The Mac didn’t answer. Check it before you leave.")
        case (.refused, _): String(localized: "This Mac doesn’t allow that.")
        case (.tooSoon, _): String(localized: "Not sent. Wait a few seconds, then try again.")
        case (.notSent, _): String(localized: "Not sent. The Mac couldn’t be reached in time.")
        case (.stale, _): String(localized: "Not sent. The picture was out of date. Try again.")
        case (.viewOnly, _): String(localized: "View only. The Mac’s owner turned off remote input.")
        }
    }

    var symbol: String {
        switch outcome {
        case .asking, .requested: "clock"
        case .confirmed: "lock.fill"
        default: "exclamationmark.triangle"
        }
    }
}
