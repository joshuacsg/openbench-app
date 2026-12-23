import Foundation

enum SharingItem: String, Codable, CodingKeyRepresentable, CaseIterable, Sendable {
    case screen, audio, microphone, clipboard, display, cover, fileToMac, fileFromMac, job
}

/// What leaves or changes this Mac right now, from the owner's point of view.
struct SharingState: Equatable {
    enum Row: Hashable {
        case screen
        case paired
        case unverified
        case item(SharingItem)
    }

    var streaming = false
    /// An engine that was told to stop and hasn't exited.
    var stopping = false
    var viewers = EngineViewers.Count.none
    /// The one paired viewer is attached to this stream.
    var attached = false
    var listening = false
    var quiet = false
    var microphone = false
    var defaultInput = false
    var clipboard = false
    var display = false
    /// The Mac's own screens are covered for the viewer.
    var cover = false
    /// Bytes are moving now. A chosen folder or an unanswered offer isn't a transfer.
    var fileToMac = false
    var fileFromMac = false
    /// The owner shared a job's output. It outlives a run of Stream.
    var job = false

    func isActive(_ item: SharingItem) -> Bool {
        switch item {
        case .screen: streaming || stopping
        case .audio: listening
        case .microphone: microphone
        case .clipboard: clipboard
        case .display: display
        case .cover: cover
        case .fileToMac: fileToMac
        case .fileFromMac: fileFromMac
        // Nobody can reach it without a stream.
        case .job: job && streaming
        }
    }

    /// Anyone can connect to the base stream, and only one viewer attaches.
    /// While the count is uncertain, assume the extra viewer is still there.
    var includesUnverified: Bool {
        let paired = attached ? 1 : 0
        switch viewers {
        case .none: return false
        case .connected(let count), .uncertain(atMost: let count): return count > paired
        }
    }

    var rows: [Row] {
        var rows: [Row] = isActive(.screen) ? [.screen] : []
        if includesUnverified { rows.append(.unverified) } else if attached { rows.append(.paired) }
        for item in SharingItem.allCases where item != .screen && isActive(item) { rows.append(.item(item)) }
        return rows
    }

    /// A stream nobody watched shared nothing.
    var used: [SharingItem] {
        SharingItem.allCases.filter {
            switch $0 {
            case .screen: viewers != .none || attached
            // Only the paired viewer can ask for it.
            case .job: isActive(.job) && attached
            default: isActive($0)
            }
        }
    }
}

/// Kept on this Mac so the owner can check later. No names, addresses, text or
/// file names belong in here.
struct LastSharing: Codable, Equatable {
    enum Outcome: String, Codable {
        case open       // Not checked yet.
        case normal
        case restored   // The previous input is selected again.
        case check      // Couldn't confirm. The owner has to look.
    }

    /// Missing while sharing. Still missing after a relaunch means the host
    /// didn't get to finish.
    var endedAt: Date?
    var items: [SharingItem: Outcome] = [:]

    static let key = "host.lastSharing.v1"
}

/// Follows one run of Stream, from switching it on until it is off.
struct SharingLog {
    private(set) var last: LastSharing?
    private(set) var unexpected = false
    private var used = Set<SharingItem>()

    init(saved: Data? = nil) {
        last = saved.flatMap { try? JSONDecoder().decode(LastSharing.self, from: $0) }
        unexpected = last != nil && last?.endedAt == nil
    }

    var data: Data? { last.flatMap { try? JSONEncoder().encode($0) } }
    /// Switched off, or cut short by a crash.
    var isOver: Bool { last?.endedAt != nil || unexpected }
    /// Items the last session used that still need an answer.
    var unchecked: [SharingItem] { SharingItem.allCases.filter { last?.items[$0] == .open } }

    /// Returns true when there is something new to save.
    mutating func observe(_ state: SharingState) -> Bool {
        guard state.streaming else { return false }
        let now = used.union(state.used)
        guard now != used else { return false }
        used = now
        unexpected = false
        last = LastSharing(items: Dictionary(uniqueKeysWithValues: now.map { ($0, .open) }))
        return true
    }

    mutating func finish(at date: Date) -> Bool {
        guard !used.isEmpty else { return false }
        used = []
        last?.endedAt = date
        return true
    }

    /// `confirm` returns nil while it can't tell. Give up only on the last try.
    mutating func check(final: Bool, _ confirm: (SharingItem) -> LastSharing.Outcome?) {
        for item in unchecked {
            if let outcome = confirm(item) ?? (final ? .check : nil) { last?.items[item] = outcome }
        }
    }

    mutating func clear() {
        last = nil
        unexpected = false
    }
}

/// A Stop that hasn't worked yet stays visible.
struct SharingStops {
    enum Phase { case none, stopping, failed }
    static let patience: Duration = .seconds(2)
    private var asked: [SharingItem: ContinuousClock.Instant] = [:]

    mutating func ask(_ item: SharingItem, now: ContinuousClock.Instant = .now) {
        if asked[item] == nil { asked[item] = now }
    }

    /// Stream on again is a new run, even while the old engine is exiting. The
    /// old run's Stop says nothing about it.
    mutating func settle(_ state: SharingState) {
        asked = asked.filter { $0.key == .screen ? state.stopping : state.isActive($0.key) }
    }

    func phase(_ item: SharingItem, now: ContinuousClock.Instant = .now) -> Phase {
        guard let start = asked[item] else { return .none }
        return start.duration(to: now) < Self.patience ? .stopping : .failed
    }
}
