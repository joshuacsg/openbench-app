import Foundation

/// Starts the temporary display once after someone connects. Retries, coming
/// back to the app and the restart caused by the display never start another.
struct WorkspaceStart: Equatable {
    enum Phase { case idle, armed, waiting, sent, done }
    static let limit = Duration.seconds(10)
    static let settle = Duration.milliseconds(300)

    struct Conditions: Equatable {
        var streaming = false
        var ready = false
        var supported = false
        /// The Mac already has this viewer's temporary display.
        var present = false
        var monitorAttached = false
        var request: AdaptiveRequest?
        /// The temporary display is on screen, or the Mac refused it.
        var settled = false
    }

    private(set) var phase = Phase.idle
    private var deadline: ContinuousClock.Instant?
    private var request: AdaptiveRequest?
    private var since: ContinuousClock.Instant?
    private var ready = false

    var pending: Bool { phase == .waiting || phase == .sent }
    /// When to look again without anything having changed. Never a time that has
    /// passed, or the clock would spin: until the companion is ready, a settled
    /// shape changes nothing.
    var due: ContinuousClock.Instant? {
        guard pending, let deadline else { return nil }
        guard phase == .waiting, ready, request != nil, let since else { return deadline }
        return min(deadline, since + Self.settle)
    }

    /// Only for a connection the person asked for.
    mutating func arm() { if phase == .idle { phase = .armed } }

    /// Skip, the first input and leaving the app all end the attempt.
    mutating func cancel() { if phase != .sent { phase = .done } }

    /// The request to send now. Returns one at most once in its lifetime.
    mutating func update(_ now: Conditions, at time: ContinuousClock.Instant) -> AdaptiveRequest? {
        if phase == .armed, now.streaming {
            phase = .waiting
            deadline = time + Self.limit
        }
        if phase == .sent, now.settled || deadline.map({ time >= $0 }) ?? true { phase = .done }
        guard phase == .waiting, let limit = deadline else { return nil }
        guard now.streaming, !now.monitorAttached, time < limit,
              !now.ready || now.supported && !now.present else {
            phase = .done
            return nil
        }
        ready = now.ready
        if now.request != request {
            request = now.request
            since = time
        }
        guard ready, let request, let since, time >= since + Self.settle else { return nil }
        phase = .sent
        deadline = time + .seconds(20) // Long enough for the stream to restart.
        return request
    }
}
