/// Counts what would have locked the Mac or put it to sleep. Shared by the
/// power tests, so that none of them touches the Mac it runs on.
@MainActor
final class FakePowerSystem: PowerSystem {
    var canLock = true
    var isLocked = false
    /// Whether macOS follows the request.
    var obeys = true
    var accepts = true
    var locks = 0
    var sleeps = 0
    var timeAsleep = Duration.zero
    var calls: Int { locks + sleeps }

    func lock() -> Bool {
        locks += 1
        if accepts, obeys { isLocked = true }
        return accepts
    }

    func sleep() -> Bool {
        sleeps += 1
        if accepts, obeys { timeAsleep += .seconds(60) }
        return accepts
    }
}
