import Combine
import CoreGraphics
import Foundation

/// The window's position as the check needs it. The desk never touches AppKit.
@MainActor
protocol RemoteCheckSurface: AnyObject {
    /// Moves the test window to the streamed display. Nil when it isn't there.
    func place(on displayID: UInt32) -> RemoteCheckRegion?
    /// The round target in global display coordinates, origin at the top left.
    var target: CGRect { get }
    /// False when another window would receive a click on the target.
    var targetExposed: Bool { get }
}

/// The Mac's side of the remote check. It alone knows the right code and
/// decides Picture, Tap and Word. Nothing here opens or edits a document.
@MainActor
final class RemoteCheckDesk: ObservableObject, HostFeature {
    nonisolated static let name = RemoteCheck.feature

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
        case tap(stray: Bool)
        case word(attempt: Int)
    }

    struct Limits {
        var tap: Duration = .seconds(20)
        var word: Duration = .seconds(60)
        /// The phone went quiet between two steps.
        var idle: Duration = .seconds(120)
    }

    @Published private(set) var display: Display = .waiting
    @Published private(set) var isOpen = false
    weak var surface: RemoteCheckSurface?

    private let filter: any EngineInputFiltering
    private let enginePID: () -> pid_t?
    private let secureInput: () -> Bool
    private let readPower: () async -> RemoteCheckPower
    private let limits: Limits
    private var reply: ((RemoteCheckEvent) -> Void)?
    private var phase = Phase.idle
    private var region: RemoteCheckRegion?
    private var code = ""
    private var word = ""
    private var typed = ""
    private var deadline: Task<Void, Never>?

    init(filter: any EngineInputFiltering, enginePID: @escaping () -> pid_t?,
         secureInput: @escaping () -> Bool, readPower: @escaping () async -> RemoteCheckPower,
         limits: Limits = Limits()) {
        self.filter = filter
        self.enginePID = enginePID
        self.secureInput = secureInput
        self.readPower = readPower
        self.limits = limits
    }

    // MARK: - Window

    func windowOpened() {
        guard !isOpen else { return }
        isOpen = true
        display = .waiting
        send(.opened)
    }

    func windowClosed() {
        guard isOpen else { return }
        isOpen = false
        end()
        display = .waiting
        send(.closed)
    }

    // MARK: - HostFeature

    func attached(_ reply: HostFeatureReply) { attach { reply.send($0) } }

    func attach(_ reply: @escaping (RemoteCheckEvent) -> Void) {
        self.reply = reply
        if isOpen { send(.opened) }
    }

    func detached() {
        reply = nil
        end()
        display = .waiting
    }

    func receive(_ payload: Data) {
        guard let request = try? JSONDecoder().decode(RemoteCheckRequest.self, from: payload) else { return }
        guard isOpen else { send(.closed); return }
        switch request {
        case .query: send(.opened)
        case .begin(let displayID): begin(displayID)
        case .choose(let choice): choose(choice)
        case .arm(let step): arm(step)
        case .cancel:
            end()
            display = .waiting
        }
    }

    // MARK: - Steps

    private func begin(_ displayID: UInt32) {
        end()
        region = surface?.place(on: displayID)
        showCode(attempt: 1)
        Task { [weak self, reply] in
            guard let self else { return }
            reply?(.power(await self.readPower()))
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
        phase = .picture(attempt: attempt)
        display = .code(code)
        wait(limits.idle)
        send(.picture(options: choices, attempt: attempt, region: region))
    }

    private func choose(_ choice: String?) {
        guard case .picture(let attempt) = phase else { return }
        if choice == code {
            phase = .awaiting(.tap)
            display = .waiting
            wait(limits.idle)
            send(.result(step: .picture, outcome: .passed, reason: nil))
        } else if choice != nil, attempt == 1 {
            showCode(attempt: 2)
        } else {
            finish(.picture, .failed, choice == nil ? .codeNotSeen : .wrongCode)
        }
    }

    private func arm(_ step: RemoteCheckStep) {
        guard phase == .awaiting(step) else { return }
        guard let pid = enginePID(), pid > 0 else { return finish(step, .notChecked, .engineMissing) }
        switch step {
        case .tap:
            // The filter comes first. Without it a tap could reach another app.
            guard filter.start(engine: pid, onInput: { [weak self] in self?.input($0) }) else {
                return finish(.tap, .failed, .filterUnavailable)
            }
            display = .target
            guard region != nil, surface?.targetExposed == true else { return finish(.tap, .notChecked, .covered) }
            phase = .tap(stray: false)
            wait(limits.tap)
            send(.armed(step: .tap, word: nil, attempt: 1))
        case .word:
            // Password fields hide keys from filters, so the word would land there.
            guard !secureInput() else { return finish(.word, .notChecked, .secureInput) }
            guard filter.isRunning else { return finish(.word, .notChecked, .filterDisabled) }
            word = RemoteCheck.words.randomElement()!
            display = .word(word)
            askForWord(attempt: 1)
        default: return
        }
    }

    private func askForWord(attempt: Int) {
        typed = ""
        phase = .word(attempt: attempt)
        wait(limits.word)
        send(.armed(step: .word, word: word, attempt: attempt))
    }

    private func input(_ input: EngineInput) {
        if input == .disabled {
            switch phase {
            case .tap: finish(.tap, .notChecked, .filterDisabled)
            case .word, .awaiting(.word): finish(.word, .notChecked, .filterDisabled)
            default: break
            }
            return
        }
        switch (phase, input) {
        case (.tap, .press(let point)):
            guard let target = surface?.target, target.contains(point) else {
                phase = .tap(stray: true)
                return
            }
            guard filter.isRunning else { return finish(.tap, .notChecked, .filterDisabled) }
            phase = .awaiting(.word)
            display = .waiting
            wait(limits.idle)
            send(.result(step: .tap, outcome: .passed, reason: nil))
        case (.tap, .unattributedPress(let point)):
            // Also covers someone clicking the target with the Mac's own mouse.
            if surface?.target.contains(point) == true { finish(.tap, .notChecked, .unattributed) }
        case (.word, .deleteBackward):
            if !typed.isEmpty { typed.removeLast() }
        case (.word(let attempt), .text(let text)):
            typed += text
            guard typed.count >= word.count else { return }
            guard filter.isRunning else { return finish(.word, .notChecked, .filterDisabled) }
            if typed.lowercased() == word { finish(.word, .passed, nil) }
            else if attempt == 1 { askForWord(attempt: 2) }
            else { finish(.word, .failed, .wrongWord) }
        default: break
        }
    }

    private func finish(_ step: RemoteCheckStep, _ outcome: RemoteCheckOutcome, _ reason: RemoteCheckReason?) {
        end()
        display = .done(passed: outcome == .passed && step == .word)
        send(.result(step: step, outcome: outcome, reason: reason))
    }

    /// Input keeps being consumed for a moment, so a late release can't escape.
    private func end() {
        deadline?.cancel()
        deadline = nil
        phase = .idle
        typed = ""
        filter.finish()
    }

    private func expire() {
        switch phase {
        case .tap(let stray): finish(.tap, .failed, stray ? .missedTarget : .nothingArrived)
        case .word: finish(.word, .failed, .noWord)
        default:
            end()
            display = .waiting
        }
    }

    private func wait(_ duration: Duration) {
        deadline?.cancel()
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            self?.expire()
        }
    }

    private func send(_ event: RemoteCheckEvent) { reply?(event) }
}
