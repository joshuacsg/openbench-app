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
/// the session asks for a frame, and only a missing answer starts a hold.
///
/// A current frame proves that the Mac's encoder and the path to this screen
/// work. It does not prove that the Mac is still capturing its display.
struct PictureFreshness {
    enum Step: Equatable { case probe, hold }

    /// An action needs a frame presented no longer ago than this. A slow or
    /// badly measured round trip must never stretch it.
    static let acceptedAge: TimeInterval = 1.5
    /// Silence before asking, while input has not been followed by a picture.
    static let activeSilence: TimeInterval = 0.35
    /// The same once a picture followed the last input. Short enough that the
    /// next tap still finds a recent picture.
    static let idleSilence: TimeInterval = 1.1
    /// Every answer is a whole keyframe, a few hundred kilobytes, so a page
    /// left on screen asks less often. The first touch then has to ask.
    static let restingSilence: TimeInterval = 5
    static let restsAfter: TimeInterval = 30
    /// How long each of the two requests has to be answered.
    static let answer: TimeInterval = 0.3
    /// A returning app or a new display gets longer before it counts as a freeze.
    static let startGrace: TimeInterval = 3

    private(set) var isHeld = false
    /// A current frame was presented since checking began or the hold started.
    private(set) var isProven = false
    private(set) var isChecking = false
    /// The person tapped Resume and no newer frame was presented yet.
    var isResuming: Bool { resumeAsked != nil }

    /// Nothing lasting is in the way. This drives the controls on screen, which
    /// must not flicker each time a still page is a second or two old.
    var isOpen: Bool { isChecking && isProven && !isHeld }
    /// The answer for an action happening now.
    var acceptsInput: Bool { isOpen && isRecent }
    var canResume: Bool { isChecking && isProven && isHeld && isRecent }
    private var isRecent: Bool { now - lastProof <= Self.acceptedAge }
    /// Set while a request is unanswered.
    private(set) var firstProbe: TimeInterval?

    /// The latest time any caller reported.
    private var now: TimeInterval = 0
    private var began: TimeInterval = 0
    private var heldAt: TimeInterval = -.infinity
    private var resumeAsked: TimeInterval?
    private(set) var lastProof: TimeInterval = 0
    private var lastInput: TimeInterval = -.infinity
    /// Like `lastInput`, but also moved by something merely held down.
    private var lastUse: TimeInterval = -.infinity
    private var lastProbe: TimeInterval = 0
    private var probes = 0
    private var newestCapture: UInt64 = 0
    private var bestDelay: TimeInterval?

    /// Start checking a new picture, or the same one after the app was away.
    mutating func begin(at time: TimeInterval, probeNow: Bool = false) {
        now = max(now, time)
        isChecking = true
        lastInput = time
        lastUse = time
        newestCapture = 0
        bestDelay = nil
        startOver(at: time, probeNow: probeNow)
    }

    /// The picture can be seen again. Frames nobody saw prove nothing now.
    mutating func uncovered(at time: TimeInterval) {
        guard isChecking else { return }
        now = max(now, time)
        startOver(at: time, probeNow: true)
    }

    private mutating func startOver(at time: TimeInterval, probeNow: Bool) {
        isProven = false
        resumeAsked = nil
        began = time
        lastProof = probeNow ? -.infinity : time
        clearProbes()
    }

    /// The person could not see a freeze now. A hold already shown stays.
    mutating func suspend() {
        isChecking = false
        isProven = false
        resumeAsked = nil
        clearProbes()
    }

    /// The person is acting or about to. Asks at once when the last proof has
    /// aged, so that a tap finds a new one by the time it is recognized.
    @discardableResult
    mutating func input(at time: TimeInterval) -> Step? {
        now = max(now, time)
        let due = lastInput >= lastProof ? lastProof + Self.activeSilence : time
        lastInput = time
        lastUse = time
        guard isChecking, firstProbe == nil, time - lastProof >= Self.activeSilence else { return nil }
        return probe(at: time, due: due)
    }

    /// Only a deliberate tap may call this. It asks for one more frame, and
    /// the hold ends in `presented` once that frame was on the glass.
    mutating func resume(at time: TimeInterval) -> Bool {
        now = max(now, time)
        guard canResume, resumeAsked == nil else { return false }
        resumeAsked = time
        lastInput = time
        lastUse = time
        clearProbes()
        _ = probe(at: time, due: time)
        return true
    }

    /// A frame reached the glass. Returns whether it proves the picture current.
    @discardableResult
    mutating func presented(captureUs: UInt64, at time: TimeInterval, clock: HostClock, rtt: TimeInterval) -> Bool {
        guard isChecking, time >= began, time > heldAt, captureUs > newestCapture else { return false }
        now = max(now, time)
        newestCapture = captureUs
        let delay = time - Double(captureUs) / 1_000_000
        bestDelay = min(bestDelay ?? delay, delay)
        // "All displays" counts from its own start and older hosts send no
        // clock. Compare those with the quickest frame of the same picture.
        let age = clock.offset.map { delay - $0 }.flatMap { (-1...60).contains($0) ? $0 : nil }
            ?? delay - (bestDelay ?? delay)
        guard age <= min(Self.acceptedAge, max(1, 2 * rtt + 0.5)) else { return false }
        isProven = true
        lastProof = max(lastProof, time)
        clearProbes()
        if let asked = resumeAsked, time > asked {
            resumeAsked = nil
            isHeld = false
        }
        return true
    }

    /// `arriving` means part of an answer is on its way but no whole frame yet.
    /// `holding` means a button, key or stroke is down on the Mac.
    mutating func tick(at time: TimeInterval, rtt: TimeInterval, arriving: Bool = false,
                       holding: Bool = false) -> Step? {
        guard isChecking else { return nil }
        now = max(now, time)
        if holding { lastUse = max(lastUse, time) }
        if let asked = resumeAsked, time - asked > Self.acceptedAge {
            // Nothing newer came. The hold stays and offers Resume again after
            // the next current frame.
            resumeAsked = nil
            isProven = false
        }
        let extra = min(max(0, rtt - 0.1), 0.9)
        guard let firstProbe else {
            let due = lastProof + silence(at: time, rtt: rtt)
            return time >= due ? probe(at: time, due: due) : nil
        }
        let due = lastProbe + Self.answer + extra
        guard time >= due else { return nil }
        // Slow links need longer for a whole keyframe. Wait, but not for ever.
        if arriving, time < firstProbe + Self.startGrace { return nil }
        if isHeld {
            if probes >= 2, resumeAsked == nil { isProven = false }
            let wait = isProven ? 0 : time < firstProbe + 10 ? 1 : 2.0
            return time >= lastProbe + wait ? probe(at: time, due: time) : nil
        }
        if probes >= 2, isProven || time >= began + Self.startGrace {
            isHeld = true
            isProven = false
            heldAt = time
            return .hold
        }
        return probe(at: time, due: due)
    }

    private func silence(at time: TimeInterval, rtt: TimeInterval) -> TimeInterval {
        // Ask early enough that the answer is here before the last one is too old.
        let idle = min(Self.idleSilence, max(Self.activeSilence, Self.acceptedAge - 0.25 - rtt))
        let active = min(Self.activeSilence + max(0, rtt - 0.1), idle)
        if isHeld { return isProven ? idle : active }
        if lastInput >= lastProof { return active }
        return time < lastUse + Self.restsAfter ? idle : Self.restingSilence
    }

    /// Count from when the request was due, so three late ticks in a row do
    /// not add up. After a longer stop here every request gets its full time.
    private mutating func probe(at time: TimeInterval, due: TimeInterval) -> Step {
        if firstProbe == nil { firstProbe = time }
        lastProbe = max(due, time - 0.05)
        probes += 1
        return .probe
    }

    private mutating func clearProbes() {
        firstProbe = nil
        probes = 0
    }
}
