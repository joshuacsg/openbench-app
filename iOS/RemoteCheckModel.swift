import Combine
import Foundation

/// The phone's side of the remote check. Input leaves this device only while
/// the Mac has said it is ready for that exact step.
@MainActor
final class RemoteCheckModel: ObservableObject {
    struct Video: Equatable {
        var connected = false
        var ready = false
        var route: ConnectionRoute?
    }

    enum Prompt: Equatable {
        case waiting
        case code(options: [String], attempt: Int)
        case tap
        case word(String, attempt: Int)
    }

    enum Availability: Equatable { case ready, windowClosed, outdatedHost, noDisplay, notConnected }

    struct Limits {
        var picture: Duration = .seconds(10)
        /// Longer than the Mac's own limits, for a Mac that stopped answering.
        var tap: Duration = .seconds(30)
        var word: Duration = .seconds(75)
    }

    @Published private(set) var run: RemoteCheckRun?
    @Published private(set) var prompt: Prompt = .waiting
    @Published private(set) var region: RemoteCheckRegion?
    @Published private(set) var windowOpen = false
    @Published private(set) var power: RemoteCheckPower?
    @Published private(set) var result: RemoteCheckResult?
    /// The display on screen. The Mac moves its test window there.
    @Published var displayID: UInt32?

    private let companion: ViewerCompanion
    private let mac: String
    private let store: RemoteCheckStore
    private let limits: Limits
    private let video: () -> Video
    private var picture: (options: [String], attempt: Int)?
    private var deadline: Task<Void, Never>?

    init(companion: ViewerCompanion, mac: String, store: RemoteCheckStore = RemoteCheckStore(),
         limits: Limits = Limits(), video: @escaping () -> Video) {
        self.companion = companion
        self.mac = mac
        self.store = store
        self.limits = limits
        self.video = video
    }

    var running: Bool { run.map { !$0.finished } ?? false }
    var rows: [RemoteCheckRow] { store.rows(mac: mac) }

    /// An unreachable companion is itself a result, so the check may start.
    var availability: Availability {
        let now = video()
        guard now.connected else { return .notConnected }
        guard companion.ready else { return .ready }
        guard companion.supports(RemoteCheck.feature) else { return .outdatedHost }
        guard windowOpen else { return .windowClosed }
        return displayID == nil ? .noDisplay : .ready
    }

    func open() {
        companion.onFeature(RemoteCheck.feature) { [weak self] payload in
            guard let self else { return }
            guard let payload else { self.detached(); return }
            guard let event = try? JSONDecoder().decode(RemoteCheckEvent.self, from: payload) else { return }
            self.receive(event)
        }
        companion.send(RemoteCheckRequest.query, to: RemoteCheck.feature)
    }

    /// Leaving throws an unfinished check away.
    func close() {
        cancel()
        companion.onFeature(RemoteCheck.feature, nil)
        windowOpen = false
    }

    func cancel() {
        guard running else { return }
        companion.send(RemoteCheckRequest.cancel, to: RemoteCheck.feature)
        clear()
        run = nil
    }

    func start() {
        guard !running, availability == .ready else { return }
        let now = video()
        clear()
        result = nil
        power = nil
        region = nil
        let route = now.route ?? ConnectionRoute(kind: .unknown)
        run = RemoteCheckRun(route: route)
        end(.connection, .passed)
        guard companion.supports(RemoteCheck.feature), let display = displayID,
              companion.send(RemoteCheckRequest.begin(displayID: display), to: RemoteCheck.feature) else {
            end(.companion, .failed, .companionUnavailable)
            return
        }
        end(.companion, .passed)
        videoChanged()
    }

    func choose(_ code: String?) {
        guard run?.current == .picture, case .code = prompt else { return }
        prompt = .waiting
        picture = nil
        guard companion.send(RemoteCheckRequest.choose(code: code), to: RemoteCheck.feature) else {
            return stop(.companionUnavailable)
        }
        wait(limits.tap) { $0.stop(.companionUnavailable) }
    }

    /// The caller may send the tap or the word only when this returns true.
    func permits(_ step: RemoteCheckStep) -> Bool {
        guard run?.current == step, companion.supports(RemoteCheck.feature), route == run?.route, video().ready else { return false }
        switch (step, prompt) {
        case (.tap, .tap), (.word, .word): return true
        default: return false
        }
    }

    /// Call whenever the connection, its route or the picture changed.
    func videoChanged() {
        guard running else { return }
        let now = video()
        guard now.connected else { return stop(.connectionLost) }
        guard route == run?.route else { return stop(.routeChanged) }
        guard run?.current == .picture else { return }
        if now.ready, let picture {
            deadline?.cancel()
            deadline = nil
            prompt = .code(options: picture.options, attempt: picture.attempt)
        } else if deadline == nil {
            prompt = .waiting
            wait(limits.picture) { $0.end(.picture, .failed, .noVideo) }
        }
    }

    private var route: ConnectionRoute { video().route ?? ConnectionRoute(kind: .unknown) }

    private func receive(_ event: RemoteCheckEvent) {
        switch event {
        case .opened: windowOpen = true
        case .closed:
            windowOpen = false
            stop(.windowClosed)
        case .power(let value): power = value
        case .picture(let options, let attempt, let region):
            guard run?.current == .picture, (2...8).contains(options.count) else { return }
            self.region = region?.valid == true ? region : nil
            picture = (options, attempt)
            videoChanged()
        case .armed(let step, let word, let attempt):
            guard run?.current == step else { return }
            switch step {
            case .tap:
                prompt = .tap
                wait(limits.tap) { $0.stop(.companionUnavailable) }
            case .word:
                guard let word, (1...20).contains(word.count), word.allSatisfy({ $0.isASCII && $0.isLowercase }) else { return }
                prompt = .word(word, attempt: attempt)
                wait(limits.word) { $0.stop(.companionUnavailable) }
            default: break
            }
        case .result(let step, let outcome, let reason):
            // The phone settles the first two steps itself.
            guard step != .connection, step != .companion, run?.current == step else { return }
            end(step, outcome, reason)
            guard let next = run?.current else { return }
            if !companion.send(RemoteCheckRequest.arm(step: next), to: RemoteCheck.feature) { stop(.companionUnavailable) }
            else { wait(limits.tap) { $0.stop(.companionUnavailable) } }
        }
    }

    private func detached() {
        windowOpen = false
        // A lost video connection takes the paired link with it. Name the cause.
        if running, !video().connected { stop(.connectionLost) }
        else { stop(.companionUnavailable) }
    }

    private func stop(_ reason: RemoteCheckReason) {
        guard running else { return }
        run?.stop(reason)
        settle()
    }

    private func end(_ step: RemoteCheckStep, _ outcome: RemoteCheckOutcome, _ reason: RemoteCheckReason? = nil) {
        clear()
        run?.end(step, outcome, reason: reason, route: route)
        settle()
    }

    private func settle() {
        guard let run, let finished = RemoteCheckResult(mac: mac, run: run) else { return }
        clear()
        switch finished.reason {
        case .connectionLost?, .routeChanged?, .companionUnavailable?, .noVideo?:
            // The Mac may still be waiting for a step.
            companion.send(RemoteCheckRequest.cancel, to: RemoteCheck.feature)
        default: break
        }
        store.save(finished)
        result = finished
    }

    private func clear() {
        deadline?.cancel()
        deadline = nil
        prompt = .waiting
        picture = nil
    }

    private func wait(_ duration: Duration, then action: @escaping (RemoteCheckModel) -> Void) {
        deadline?.cancel()
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            guard let self else { return }
            self.deadline = nil
            action(self)
        }
    }
}
