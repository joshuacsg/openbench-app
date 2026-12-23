/// Counts what would have locked the Mac or put it to sleep. Shared by the
/// power tests, so that none of them touches the Mac it runs on.
@MainActor
final class FakePowerSystem: PowerSystem {
    var canLock = true
    /// Runs while the lock is being requested, before any answer.
    var onLock: () -> Void = {}
    /// Whether the Mac really goes to sleep. Nobody can tell for a lock.
    var obeys = true
    var accepts = true
    var locks = 0
    var sleeps = 0
    var slept = Duration.zero
    private var readings = 0
    /// The real one compares two clocks that are read one after the other, so it
    /// also moves while the Mac is awake. This one gains a tick every time.
    var timeAsleep: Duration {
        readings += 1
        return slept + .nanoseconds(readings * 41)
    }
    var calls: Int { locks + sleeps }

    func lock() -> Bool {
        locks += 1
        onLock()
        return accepts
    }

    func sleep() -> Bool {
        sleeps += 1
        if accepts, obeys { slept += .seconds(60) }
        return accepts
    }
}
