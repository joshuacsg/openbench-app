import Combine
import CoreGraphics
import Foundation

/// The window's position as the check needs it. The desk never touches AppKit.
@MainActor
protocol RemoteCheckSurface: AnyObject {
    /// Moves the test window to the streamed display. Nil when it isn't there.
    func place(on displayID: UInt32) -> RemoteCheckRegion?
    /// Where the window is now. Someone may have dragged it since.
    var region: RemoteCheckRegion? { get }
    /// False when another window hides the target.
    var targetExposed: Bool { get }
}

/// The Mac's side of the remote check. It alone knows the right code and
/// decides Picture, Tap and Word. It compares test packets from the paired link
/// with its own window, and neither watches nor posts any system input.
@MainActor
final class RemoteCheckDesk: ObservableObject, HostFeature {
    nonisolated static let name = RemoteCheck.feature
    /// It only changes its own test window, which the owner opened.
    nonisolated static let worksInViewOnly = true

    enum Display: Equatable {
        case waiting
        case code(String)
        case target
        case word(String)
        case done(passed: Bool)
    }

    private enum Phase: Equatable {
        case idle
        case picture(attempt: Int)
        case awaiting(RemoteCheckStep)
        case tap(missed: Bool)
        case word(attempt: Int)
    }

    struct Limits {
        var picture: Duration = .seconds(120)
        /// The phone went quiet between two steps.
        var handoff: Duration = .seconds(30)
        var tap: Duration = .seconds(20)
        var word: Duration = .seconds(60)
    }

    @Published private(set) var display: Display = .waiting
    /// New each time the window opens. Nil while it is closed.
    @Published private(set) var window: UUID?
    weak var surface: RemoteCheckSurface?

    private let readPower: () async -> RemoteCheckPower
    private let limits: Limits
    private let now: () -> ContinuousClock.Instant
    private var reply: ((RemoteCheckEvent) -> Void)?
    private var phase = Phase.idle
    /// The only question that can still be answered.
    private var ticket: RemoteCheckTicket?
    private var expires = ContinuousClock.now
    private var used = Set<UUID>()
    private var region: RemoteCheckRegion?
    private var code = ""
    private var word = ""
    private var deadline: Task<Void, Never>?

    init(readPower: @escaping () async -> RemoteCheckPower, limits: Limits = Limits(),
         now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.readPower = readPower
        self.limits = limits
        self.now = now
    }

    // MARK: - Window

    func windowOpened() {
        guard window == nil else { return }
        let id = UUID()
        window = id
        used = []
        display = .waiting
        send(.opened(window: id))
    }

    func windowClosed() {
        guard window != nil else { return }
        window = nil
        end()
        display = .waiting
        send(.closed)
    }

    // MARK: - HostFeature

    func attached(_ reply: HostFeatureReply) { attach { reply.send($0) } }

    func attach(_ reply: @escaping (RemoteCheckEvent) -> Void) {
        detached()
        self.reply = reply
        if let window { send(.opened(window: window)) }
    }

    func detached() {
        reply = nil
        end()
        display = .waiting
    }

    func receive(_ payload: Data) {
        guard let request = try? JSONDecoder().decode(RemoteCheckRequest.self, from: payload) else { return }
        guard let window else { send(.closed); return }
        switch request {
        case .query: send(.opened(window: window))
        case .begin(let run, let target, let displayID):
            guard target == window, used.insert(run).inserted else { return }
            begin(run, displayID)
        case .answer(let ticket, let answer):
            guard ticket == self.ticket else { return }
            // The timer may not have had its turn yet.
            guard now() < expires else { return expire() }
            receive(answer)
        case .cancel(let run):
            guard run == ticket?.run else { return }
            end()
            display = .waiting
        }
    }

    // MARK: - Steps

    /// Everything that isn't the answer to the open question is dropped.
    private func receive(_ answer: RemoteCheckAnswer) {
        switch (phase, answer) {
        case (.picture(let attempt), .code(let choice)): choose(choice, attempt)
        case (.awaiting(let step), .ready(let asked)) where step == asked: arm(step)
        case (.tap, .tap(let x, let y)): tapped(CGPoint(x: x, y: y))
        case (.word(let attempt), .word(let text)):
            if text.lowercased() == word { finish(.word, .passed, nil) }
            else if attempt == 1 { askForWord(attempt: 2) }
            else { finish(.word, .failed, .wrongWord) }
        default: break
        }
    }

    private func begin(_ run: UUID, _ displayID: UInt32) {
        end()
        ticket = RemoteCheckTicket(run: run, number: 0)
        region = surface?.place(on: displayID)
        showCode(attempt: 1)
        Task { [weak self, reply] in
            guard let self else { return }
            reply?(.power(run: run, await self.readPower()))
        }
    }

    private func showCode(attempt: Int) {
        var options = Set<String>()
        // Never offer the previous code again.
        while options.count < 6 {
            let next = String(Int.random(in: 1000...9999))
            if next != code { options.insert(next) }
        }
        let choices = options.shuffled()
        code = choices.randomElement()!
        display = .code(code)
        ask(.picture(attempt: attempt), within: limits.picture) { ticket, limit in
            .picture(ticket, limit: limit, options: choices, attempt: attempt, region: region)
        }
    }

    private func choose(_ choice: String?, _ attempt: Int) {
        if choice == code { pass(.picture, then: .tap) }
        else if choice != nil, attempt == 1 { showCode(attempt: 2) }
        else { finish(.picture, .failed, choice == nil ? .codeNotSeen : .wrongCode) }
    }

    private func arm(_ step: RemoteCheckStep) {
        switch step {
        case .tap:
            // Someone who can't see the target could still hit it by guessing.
            guard region != nil, surface?.targetExposed == true else { return finish(.tap, .notChecked, .covered) }
            display = .target
            askForTap(missed: false, within: limits.tap)
        case .word:
            word = RemoteCheck.words.randomElement()!
            display = .word(word)
            askForWord(attempt: 1)
        default: return
        }
    }

    private func askForTap(missed: Bool, within limit: Duration) {
        ask(.tap(missed: missed), within: limit) { ticket, limit in
            .armed(ticket, limit: limit, step: .tap, word: nil, attempt: 1)
        }
    }

    private func tapped(_ position: CGPoint) {
        guard let region = surface?.region else { return finish(.tap, .notChecked, .covered) }
        if RemoteCheckLayout.hits(region.content(position)) { pass(.tap, then: .word) }
        // A miss doesn't buy more time.
        else { askForTap(missed: true, within: now().duration(to: expires)) }
    }

    private func askForWord(attempt: Int) {
        ask(.word(attempt: attempt), within: limits.word) { ticket, limit in
            .armed(ticket, limit: limit, step: .word, word: word, attempt: attempt)
        }
    }

    // MARK: - Questions

    /// Replaces the open question, so an answer to the previous one is dropped.
    private func ask(_ next: Phase, within limit: Duration,
                     _ event: (RemoteCheckTicket, _ limit: Int) -> RemoteCheckEvent) {
        guard let current = ticket else { return }
        let ticket = RemoteCheckTicket(run: current.run, number: current.number + 1)
        self.ticket = ticket
        phase = next
        expires = now().advanced(by: limit)
        deadline?.cancel()
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: limit) } catch { return }
            self?.expire()
        }
        send(event(ticket, Int(limit / .milliseconds(1))))
    }

    private func pass(_ step: RemoteCheckStep, then next: RemoteCheckStep) {
        display = .waiting
        ask(.awaiting(next), within: limits.handoff) { ticket, _ in
            .result(ticket, step: step, outcome: .passed, reason: nil)
        }
    }

    private func finish(_ step: RemoteCheckStep, _ outcome: RemoteCheckOutcome, _ reason: RemoteCheckReason?) {
        guard let last = ticket else { return }
        end()
        display = .done(passed: outcome == .passed && step == .word)
        send(.result(RemoteCheckTicket(run: last.run, number: last.number + 1), step: step, outcome: outcome, reason: reason))
    }

    private func end() {
        deadline?.cancel()
        deadline = nil
        ticket = nil
        phase = .idle
    }

    private func expire() {
        switch phase {
        case .idle: break
        case .picture: finish(.picture, .notChecked, .noAnswer)
        case .awaiting(let step): finish(step, .notChecked, .noAnswer)
        case .tap(let missed): finish(.tap, missed ? .failed : .notChecked, missed ? .missedTarget : .noAnswer)
        case .word: finish(.word, .notChecked, .noAnswer)
        }
    }

    private func send(_ event: RemoteCheckEvent) { reply?(event) }
}
