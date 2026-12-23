import Foundation

/// What locking and sleeping need from macOS. Tests use a fake, because the
/// real one locks or sleeps the Mac they run on.
@MainActor
protocol PowerSystem: AnyObject {
    var canLock: Bool { get }
    /// Whether the request went out. macOS has no supported way to tell that the
    /// screen is locked, so there is nothing here to ask.
    func lock() -> Bool
    func sleep() -> Bool
    /// Grows while the Mac sleeps. Awake, it still moves by a clock tick or more
    /// between two readings.
    var timeAsleep: Duration { get }
}

/// Checks and runs power requests. Everything is decided here on the Mac: the
/// ticket's age, its single use, the pace, and consent both when asked and
/// again when run.
@MainActor
final class PowerRunner {
    struct Limits {
        var ticket: Duration = .seconds(5)
        var between: Duration = .seconds(10)
        /// Lets the answer leave before the network goes down.
        var beforeSleep: Duration = .milliseconds(250)
        /// macOS gives apps up to 30 seconds before it sleeps.
        var fallingAsleep: Duration = .seconds(35)
        /// Less than this is the clocks, not sleep.
        var asleep: Duration = .seconds(1)
        var look: Duration = .milliseconds(100)
    }

    typealias Allowed = @MainActor () -> Set<PowerAction>
    typealias Answer = @MainActor (PowerWire.Reply) -> Void

    /// Ends audio, the microphone, copy sharing and the temporary display.
    var beforeSleep: () -> Void = {}
    /// Remove screen covers before sending an authorized Lock Screen shortcut.
    var beforeLock: () -> Void = {}

    private let system: any PowerSystem
    private let limits: Limits
    private let now: () -> ContinuousClock.Instant
    private var ticket: (id: UUID, value: UUID, action: PowerAction, until: ContinuousClock.Instant)?
    /// Survives a reconnect, so dropping the link doesn't reset the pace.
    private var last: ContinuousClock.Instant?
    private var running: Task<Void, Never>?
    private var blocks = 0

    init(system: any PowerSystem, limits: Limits = Limits(), now: @escaping () -> ContinuousClock.Instant = { .now }) {
        (self.system, self.limits, self.now) = (system, limits, now)
    }

    var canLock: Bool { system.canLock }

    func possible(_ consents: Set<PowerAction>) -> Set<PowerAction> {
        system.canLock ? consents : consents.subtracting([.lock])
    }

    func ask(_ id: UUID, _ action: PowerAction, allowed: Allowed, answer: Answer) {
        ticket = nil
        if let refusal = refusal(action, allowed) { answer(.state(id: id, state: refusal)); return }
        let value = UUID()
        ticket = (id, value, action, now().advanced(by: limits.ticket))
        answer(.ticket(id: id, ticket: value))
    }

    func run(_ id: UUID, _ value: UUID, allowed: @escaping Allowed, answer: @escaping Answer) {
        guard let ticket, ticket.id == id, ticket.value == value, now() < ticket.until else {
            answer(.state(id: id, state: .expired))
            return
        }
        self.ticket = nil
        if let refusal = refusal(ticket.action, allowed) { answer(.state(id: id, state: refusal)); return }
        last = now()
        running?.cancel()
        switch ticket.action {
        // The best answer there is. Nothing confirms a lock, so nothing waits
        // for it, and a Mac that is locked already gets the shortcut as well.
        case .lock:
            beforeLock()
            answer(.state(id: id, state: system.lock() ? .requested : .failed))
        case .sleep: sleep(id, allowed, answer)
        }
    }

    /// The viewer left. What already started goes on, and nothing new can.
    func dropTicket() { ticket = nil }

    /// View only was switched on. A sleep that macOS wasn't asked for yet is off.
    func block() {
        ticket = nil
        blocks += 1
    }

    private func refusal(_ action: PowerAction, _ allowed: Allowed) -> PowerWire.State? {
        guard possible(allowed()).contains(action) else { return .refused }
        if let last, last.duration(to: now()) < limits.between { return .tooSoon }
        return nil
    }

    private func sleep(_ id: UUID, _ allowed: @escaping Allowed, _ answer: @escaping Answer) {
        beforeSleep()
        answer(.state(id: id, state: .requested))
        let blocks = blocks
        running = Task { [weak self, limits] in
            do { try await Task.sleep(for: limits.beforeSleep) } catch { return }
            guard let self else { return }
            guard allowed().contains(.sleep), blocks == self.blocks else { answer(.state(id: id, state: .refused)); return }
            let before = self.system.timeAsleep
            guard self.system.sleep() else { answer(.state(id: id, state: .failed)); return }
            // Accepting the request doesn't mean that the Mac goes to sleep.
            let slept = await Self.wait(limits.fallingAsleep, limits.look) { [weak self] in
                self.map { $0.system.timeAsleep - before > limits.asleep } ?? true
            }
            if slept == false { answer(.state(id: id, state: .failed)) }
        }
    }

    /// Nil when cancelled.
    private static func wait(_ limit: Duration, _ look: Duration, until done: () -> Bool) async -> Bool? {
        let deadline = ContinuousClock.now.advanced(by: limit)
        while !done() {
            guard ContinuousClock.now < deadline else { return false }
            do { try await Task.sleep(for: look) } catch { return nil }
        }
        return true
    }
}
