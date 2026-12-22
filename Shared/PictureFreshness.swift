import Foundation

/// The Mac's clock as seen from here, from the midpoint of each ping.
struct HostClock {
    private var samples: [(offset: TimeInterval, error: TimeInterval)] = []

    /// Local time minus the Mac's time.
    var offset: TimeInterval? { samples.min { $0.error < $1.error }?.offset }

    mutating func pong(hostUs: UInt64, sent: TimeInterval, received: TimeInterval) {
        guard received >= sent else { return }
        let sample = (offset: (sent + received) / 2 - Double(hostUs) / 1_000_000, error: (received - sent) / 2)
        // Either clock stops during sleep. Drop samples the new one rules out.
        samples.removeAll { abs($0.offset - sample.offset) > $0.error + sample.error + 0.05 }
        samples.append(sample)
        if samples.count > 8 { samples.removeFirst() }
    }
}

/// Decides whether the picture on screen is still the Mac's current one. It
/// has no clock and no network. The session supplies times and sends probes.
///
/// A still Mac may send no video, so silence is not a fault. After a silence
/// the session asks for a frame, and only a missing answer stops input.
struct PictureFreshness {
    enum Step: Equatable { case probe, hold }

    /// Silence before asking, while input has not been followed by a picture.
    static let activeSilence: TimeInterval = 0.35
    /// The same once a picture followed the last input. Every answer is a whole
    /// keyframe, a few hundred kilobytes, so a page left on screen asks less
    /// often. The first touch goes back to `activeSilence`.
    static let idleSilence: TimeInterval = 2
    static let restingSilence: TimeInterval = 5
    static let restsAfter: TimeInterval = 10
    /// How long each of the two requests has to be answered.
    static let answer: TimeInterval = 0.3
    /// A returning app or a new display gets longer before it counts as a freeze.
    static let startGrace: TimeInterval = 3

    private(set) var isHeld = false
    /// A current frame was presented since checking began or the hold started.
    private(set) var isProven = false
    private(set) var isChecking = false

    var acceptsInput: Bool { isChecking && isProven && !isHeld }
    var canResume: Bool { isChecking && isProven && isHeld }
    /// Set while a request is unanswered.
    private(set) var firstProbe: TimeInterval?

    private var began: TimeInterval = 0
    private var heldAt: TimeInterval = -.infinity
    private var lastProof: TimeInterval = 0
    private var lastInput: TimeInterval = -.infinity
    private var lastProbe: TimeInterval = 0
    private var probes = 0
    private var newestCapture: UInt64 = 0
    private var bestDelay: TimeInterval?

    /// Start checking a new picture, or the same one after the app was away.
    mutating func begin(at now: TimeInterval, probeNow: Bool = false) {
        isChecking = true
        isProven = false
        began = now
        lastProof = probeNow ? -.infinity : now
        lastInput = now
        newestCapture = 0
        bestDelay = nil
        clearProbes()
    }

    /// The person could not see a freeze now. A hold already shown stays.
    mutating func suspend() {
        isChecking = false
        isProven = false
        clearProbes()
    }

    mutating func input(at now: TimeInterval) { lastInput = now }

    /// Only a deliberate tap may call this.
    mutating func resume(at now: TimeInterval) -> Bool {
        guard canResume else { return false }
        isHeld = false
        lastInput = now // Check again at once if the last answer is old.
        return true
    }

    /// A frame reached the glass. Returns whether it proves the picture current.
    @discardableResult
    mutating func presented(captureUs: UInt64, at time: TimeInterval, clock: HostClock, rtt: TimeInterval) -> Bool {
        guard isChecking, time > heldAt, captureUs > newestCapture else { return false }
        newestCapture = captureUs
        let delay = time - Double(captureUs) / 1_000_000
        bestDelay = min(bestDelay ?? delay, delay)
        // "All displays" counts from its own start and older hosts send no
        // clock. Compare those with the quickest frame of the same picture.
        let age = clock.offset.map { delay - $0 }.flatMap { (-1...60).contains($0) ? $0 : nil }
            ?? delay - (bestDelay ?? delay)
        guard age <= max(1, 2 * rtt + 0.5) else { return false }
        isProven = true
        lastProof = max(lastProof, time)
        clearProbes()
        return true
    }

    /// `arriving` means part of an answer is on its way but no whole frame yet.
    mutating func tick(at now: TimeInterval, rtt: TimeInterval, arriving: Bool = false) -> Step? {
        guard isChecking else { return nil }
        let extra = max(0, rtt - 0.1)
        guard let firstProbe else {
            let due = lastProof + silence(at: now, extra: extra)
            return now >= due ? probe(at: now, due: due) : nil
        }
        let due = lastProbe + Self.answer + extra
        guard now >= due else { return nil }
        // Slow links need longer for a whole keyframe. Wait, but not for ever.
        if arriving, now < firstProbe + Self.startGrace { return nil }
        if isHeld {
            if probes >= 2 { isProven = false }
            let wait = isProven ? 0 : now < firstProbe + 10 ? 1 : Self.idleSilence
            return now >= lastProbe + wait ? probe(at: now, due: now) : nil
        }
        if probes >= 2, isProven || now >= began + Self.startGrace {
            isHeld = true
            isProven = false
            heldAt = now
            return .hold
        }
        return probe(at: now, due: due)
    }

    private func silence(at now: TimeInterval, extra: TimeInterval) -> TimeInterval {
        if isHeld ? !isProven : lastInput >= lastProof { return Self.activeSilence + extra }
        return now < lastInput + Self.restsAfter ? Self.idleSilence : Self.restingSilence
    }

    /// Count from when the request was due, so three late ticks in a row do
    /// not add up. After a longer stop here every request gets its full time.
    private mutating func probe(at now: TimeInterval, due: TimeInterval) -> Step {
        if firstProbe == nil { firstProbe = now }
        lastProbe = max(due, now - 0.05)
        probes += 1
        return .probe
    }

    private mutating func clearProbes() {
        firstProbe = nil
        probes = 0
    }
}
