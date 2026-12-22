import AppKit
import Foundation

/// Time that keeps running during sleep and ignores the wall clock. It starts
/// over at every boot, so a reading only means something with its boot id.
struct SharingClock: Sendable {
    var nanoseconds: @Sendable () -> UInt64
    var boot: String

    static let system = SharingClock(nanoseconds: { mach_continuous_nanoseconds() }, boot: bootSession())

    private static func mach_continuous_nanoseconds() -> UInt64 {
        // The same clock as mach_continuous_time, already in nanoseconds.
        clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
    }

    private static func bootSession() -> String {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else { return "" }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0 else { return "" }
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }
}

struct SharingDeadline: Codable, Equatable {
    static let key = "host.sharingDeadline.v1"
    private let boot: String
    private var due: UInt64

    init(after duration: TimeInterval, clock: SharingClock) {
        boot = clock.boot
        due = clock.nanoseconds() + UInt64(duration * 1e9)
    }

    /// Zero once it passed. After a restart nobody can tell, so it passed.
    func remaining(_ clock: SharingClock) -> TimeInterval {
        let now = clock.nanoseconds()
        guard boot == clock.boot, !boot.isEmpty, due > now else { return 0 }
        return Double(due - now) / 1e9
    }

    func extended(by duration: TimeInterval) -> SharingDeadline {
        var next = self
        next.due += UInt64(duration * 1e9)
        return next
    }
}

/// The Mac owns the end time. Viewers only hear about it.
@MainActor
final class SharingPeriod: ObservableObject {
    /// Minutes. Zero is "When I stop it".
    static let choices = [0, 30, 60, 120, 240]
    static let extensionMinutes = 30
    private static let limitKey = "host.sharingLimitMinutes"

    @Published private(set) var limit: Int
    @Published private(set) var deadline: SharingDeadline?
    /// For display only. Recalculated, because the wall clock can change.
    @Published private(set) var endsAt: Date?
    @Published private(set) var endedAt: Date?
    @Published private(set) var notice: String?

    /// Stop everything now.
    var onExpire: (() -> Void)?
    /// Seconds left, or nil without a limit.
    var onChange: ((TimeInterval?) -> Void)?
    /// Runs just before `onExpire`. Returns whether a viewer needs a moment to
    /// receive the news.
    var announceEnd: (() -> Bool)?

    private let clock: SharingClock
    private let defaults: UserDefaults
    private let confirmOwner: @MainActor () async -> Bool
    private var running = false
    private var ticking: Task<Void, Never>?
    private var asking = false

    init(clock: SharingClock = .system, defaults: UserDefaults = .standard,
         confirmOwner: @escaping @MainActor () async -> Bool = {
             await LocalOwner.confirm(String(localized: "keep sharing this Mac for longer"))
         }) {
        self.clock = clock
        self.defaults = defaults
        self.confirmOwner = confirmOwner
        let saved = defaults.integer(forKey: Self.limitKey)
        limit = Self.choices.contains(saved) ? saved : 0
        deadline = defaults.data(forKey: SharingDeadline.key)
            .flatMap { try? JSONDecoder().decode(SharingDeadline.self, from: $0) }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    /// A saved period that ran out while the host was closed or the Mac was off.
    var hasPassed: Bool { deadline.map { $0.remaining(clock) == 0 } ?? false }

    // MARK: - Stream

    /// Switching Stream on starts a full period. A relaunch that resumes by
    /// itself keeps the original end.
    func begin(resuming: Bool) {
        running = true
        endedAt = nil
        notice = nil
        if !(resuming && deadline != nil) {
            deadline = limit > 0 ? SharingDeadline(after: Double(limit) * 60, clock: clock) : nil
        }
        // Saved before the engine launches, so a crash can't lose it.
        changed()
    }

    /// The owner ended it, or time ran out. Only the second one stays on disk,
    /// to keep an automatic start from sharing again.
    func end() {
        running = false
        ticking?.cancel()
        endsAt = nil
        guard !hasPassed else { return }
        deadline = nil
        save()
    }

    // MARK: - Owner

    /// Shorter is always fine. Longer needs the owner, because a viewer with
    /// input can click this menu as well.
    func choose(_ minutes: Int) async {
        guard Self.choices.contains(minutes), minutes != limit else { return }
        guard running else {
            setLimit(minutes)
            return
        }
        let left = deadline?.remaining(clock)
        if let left, minutes == 0 || Double(minutes) * 60 > left {
            guard await confirmed() else { return }
        }
        setLimit(minutes)
        deadline = minutes > 0 ? SharingDeadline(after: Double(minutes) * 60, clock: clock) : nil
        changed()
    }

    func extend() async {
        guard running, deadline != nil, await confirmed(), let current = deadline else { return }
        deadline = current.extended(by: Double(Self.extensionMinutes) * 60)
        changed()
    }

    /// Time can run out while the password prompt is open. Then it is too late.
    private func confirmed() async -> Bool {
        guard !asking else { return false }
        asking = true
        defer { asking = false }
        let allowed = await confirmOwner()
        guard running, !hasPassed else { return false }
        notice = allowed ? nil : String(localized: "Couldn’t confirm that you own this Mac. The end time hasn’t changed.")
        return allowed
    }

    private func setLimit(_ minutes: Int) {
        limit = minutes
        defaults.set(minutes, forKey: Self.limitKey)
    }

    // MARK: - Time

    var remaining: TimeInterval? { deadline?.remaining(clock) }

    private func changed() {
        save()
        onChange?(remaining)
        tick()
    }

    func tick() {
        ticking?.cancel()
        guard running, let left = remaining else {
            endsAt = nil
            return
        }
        guard left > 0 else {
            expire()
            return
        }
        let end = Date().addingTimeInterval(left)
        if endsAt.map({ abs($0.timeIntervalSince(end)) > 1 }) ?? true { endsAt = end }
        ticking = Task { [weak self] in
            // The default clock also counts sleep, so this is due on wake.
            do { try await Task.sleep(for: .seconds(min(1, left))) } catch { return }
            self?.tick()
        }
    }

    private func expire() {
        endedAt = Date()
        endsAt = nil
        running = false
        guard announceEnd?() == true else {
            onExpire?()
            return
        }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            // Unless the owner switched it off and on again in that moment.
            if let self, !self.running { self.onExpire?() }
        }
    }

    private func save() {
        if let deadline, let data = try? JSONEncoder().encode(deadline) {
            defaults.set(data, forKey: SharingDeadline.key)
        } else { defaults.removeObject(forKey: SharingDeadline.key) }
    }
}
