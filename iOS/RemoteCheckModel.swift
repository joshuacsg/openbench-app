import Combine
import Foundation

/// The part of the paired link the check uses.
@MainActor
protocol RemoteCheckLink: AnyObject {
    var ready: Bool { get }
    /// The viewer ended the pairing link itself, or has none.
    var closed: Bool { get }
    func supports(_ name: String) -> Bool
    @discardableResult func send<Value: Encodable>(_ value: Value, to name: String) -> Bool
    func onFeature(_ name: String, _ handler: ((_ payload: Data?) -> Void)?)
}

#if os(iOS) || COMPANION_SESSION_TEST
extension ViewerCompanion: RemoteCheckLink {
    var closed: Bool { state == .unpaired }
    @discardableResult
    func send<Value: Encodable>(_ value: Value, to name: String) -> Bool { send(value, to: name, acting: false) }
}
#endif

/// The phone's side of the remote check. It answers one question at a time, only
/// over the paired link, and only while the Mac still waits for that answer.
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
        /// For a Mac that stopped answering.
        var reply: Duration = .seconds(10)
    }

    @Published private(set) var run: RemoteCheckRun?
    @Published private(set) var prompt: Prompt = .waiting
    @Published private(set) var region: RemoteCheckRegion?
    @Published private(set) var window: UUID?
    @Published private(set) var power: RemoteCheckPower?
    @Published private(set) var result: RemoteCheckResult?
    /// The display on screen. The Mac moves its test window there.
    @Published var displayID: UInt32?

    private let companion: any RemoteCheckLink
    private let mac: String
    private let store: RemoteCheckStore
    private let limits: Limits
    private let video: () -> Video
    private var picture: (options: [String], attempt: Int)?
    /// The question that can be answered now. An answer uses it up.
    private var ticket: RemoteCheckTicket?
    private var seen = 0
    /// When the last packet left. The Mac starts waiting after that, so counting
    /// its limit from here always ends first.
    private var asked = ContinuousClock.now
    private var expires = ContinuousClock.now
    private var deadline: Task<Void, Never>?

    init(companion: any RemoteCheckLink, mac: String, store: RemoteCheckStore = RemoteCheckStore(),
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
        guard window != nil else { return .windowClosed }
        return displayID == nil ? .noDisplay : .ready
    }

    func open() {
        companion.onFeature(RemoteCheck.feature) { [weak self] payload in
            guard let self else { return }
            guard let payload else { self.detached(); return }
            guard let event = try? JSONDecoder().decode(RemoteCheckEvent.self, from: payload) else { return }
            self.receive(event)
        }
        send(.query)
    }

    /// Leaving throws an unfinished check away.
    func close() {
        cancel()
        companion.onFeature(RemoteCheck.feature, nil)
        window = nil
    }

    func cancel() {
        guard running, let run else { return }
        send(.cancel(run: run.id))
        clear()
        self.run = nil
    }

    func start() {
        guard !running, availability == .ready else { return }
        clear()
        result = nil
        power = nil
        region = nil
        seen = 0
        let run = RemoteCheckRun(route: route)
        self.run = run
        end(.connection, .passed)
        guard companion.supports(RemoteCheck.feature), let displayID, let window,
              send(.begin(run: run.id, window: window, displayID: displayID)) else {
            end(.companion, .failed, .companionUnavailable)
            return
        }
        end(.companion, .passed)
        videoChanged()
    }

    // MARK: - Answers

    func choose(_ code: String?) {
        guard permits(.picture) else { return }
        answer(.code(code))
    }

    /// `point` is where the person touched the cropped picture of that size.
    func tap(_ point: CGPoint, in size: CGSize) {
        guard permits(.tap), let position = region?.position(point, in: size) else { return }
        answer(.tap(x: position.x, y: position.y))
    }

    func type(_ text: String) {
        let word = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard permits(.word), (1...20).contains(word.count) else { return }
        answer(.word(word))
    }

    /// The Mac is still waiting for this step, and the picture is live.
    func permits(_ step: RemoteCheckStep) -> Bool {
        guard ticket != nil, .now < expires, run?.current == step, companion.supports(RemoteCheck.feature),
              route == run?.route, video().ready else { return false }
        switch (step, prompt) {
        case (.picture, .code), (.tap, .tap), (.word, .word): return true
        default: return false
        }
    }

    private func answer(_ answer: RemoteCheckAnswer) {
        guard let ticket else { return }
        self.ticket = nil
        picture = nil
        prompt = .waiting
        guard send(.answer(ticket, answer)) else { return stop(.companionUnavailable) }
        awaitReply()
    }

    @discardableResult
    private func send(_ request: RemoteCheckRequest) -> Bool {
        asked = .now
        return companion.send(request, to: RemoteCheck.feature)
    }

    // MARK: - Events

    /// Call whenever the connection, its route or the picture changed.
    func videoChanged() {
        guard running else { return }
        let now = video()
        guard now.connected else { return stop(.connectionLost) }
        guard route == run?.route else { return stop(.routeChanged) }
        guard run?.current == .picture else { return }
        if now.ready, let picture {
            guard prompt == .waiting else { return }
            show(.code(options: picture.options, attempt: picture.attempt))
        } else if prompt != .waiting || deadline == nil {
            prompt = .waiting
            wait(until: .now.advanced(by: limits.picture)) {
                // With a picture on screen, it is the Mac's code that never came.
                if $0.video().ready { $0.stop(.companionUnavailable) } else { $0.end(.picture, .failed, .noVideo) }
            }
        }
    }

    private var route: ConnectionRoute { video().route ?? ConnectionRoute(kind: .unknown) }

    private func receive(_ event: RemoteCheckEvent) {
        switch event {
        case .opened(let id):
            if let window, window != id { stop(.windowClosed) }
            window = id
        case .closed:
            window = nil
            stop(.windowClosed)
        case .power(let id, let value):
            if id == run?.id { power = value }
        case .picture(let ticket, let limit, let options, let attempt, let region):
            guard run?.current == .picture, (2...8).contains(options.count), accept(ticket, limit) else { return }
            self.region = region?.valid == true ? region : nil
            picture = (options, attempt)
            prompt = .waiting
            deadline?.cancel()
            deadline = nil
            videoChanged()
        case .armed(let ticket, let limit, let step, let word, let attempt):
            guard run?.current == step else { return }
            switch step {
            case .tap:
                if accept(ticket, limit) { show(.tap) }
            case .word:
                guard let word, (1...20).contains(word.count), word.allSatisfy({ $0.isASCII && $0.isLowercase }),
                      accept(ticket, limit) else { return }
                show(.word(word, attempt: attempt))
            default: break
            }
        case .result(let ticket, let step, let outcome, let reason):
            // The phone settles the first two steps itself.
            guard step != .connection, step != .companion, run?.current == step, accept(ticket, 0) else { return }
            end(step, outcome, reason)
            guard let next = run?.current else { return }
            self.ticket = ticket
            answer(.ready(next))
        }
    }

    /// Only this run, and only a question that hasn't been seen yet.
    private func accept(_ ticket: RemoteCheckTicket, _ limit: Int) -> Bool {
        guard ticket.run == run?.id, ticket.number > seen else { return false }
        seen = ticket.number
        self.ticket = ticket
        expires = asked.advanced(by: .milliseconds(min(max(limit, 0), 600_000)))
        return true
    }

    /// Takes the question away when the Mac stops waiting. The Mac still says how
    /// the step ended.
    private func show(_ next: Prompt) {
        prompt = next
        wait(until: expires) {
            $0.ticket = nil
            $0.picture = nil
            $0.prompt = .waiting
            $0.awaitReply()
        }
    }

    private func awaitReply() {
        wait(until: .now.advanced(by: limits.reply)) { $0.stop(.companionUnavailable) }
    }

    private func detached() {
        window = nil
        guard running, let id = run?.id else { return }
        // A lost video connection takes the paired link with it. Name the cause.
        guard video().connected else { return stop(.connectionLost) }
        clear()
        // The viewer closes the link itself in the background. That says nothing
        // about the route, and its state shows it only once this call returns.
        Task { [weak self] in
            guard let self, self.running, self.run?.id == id else { return }
            if self.companion.closed { self.run = nil } else { self.stop(.companionUnavailable) }
        }
    }

    // MARK: - Ending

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
            send(.cancel(run: run.id))
        default: break
        }
        if finished.reason?.abandoned != true { store.save(finished) }
        result = finished
    }

    private func clear() {
        deadline?.cancel()
        deadline = nil
        prompt = .waiting
        picture = nil
        ticket = nil
    }

    private func wait(until instant: ContinuousClock.Instant, then action: @escaping (RemoteCheckModel) -> Void) {
        deadline?.cancel()
        deadline = Task { [weak self] in
            do { try await Task.sleep(until: instant, clock: .continuous) } catch { return }
            guard let self else { return }
            self.deadline = nil
            action(self)
        }
    }
}
