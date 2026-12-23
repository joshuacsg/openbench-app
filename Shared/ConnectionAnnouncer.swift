import Foundation

/// Decides what VoiceOver hears about a connection, and when. The view reports
/// every change to `observe`, then asks `settle` once the state has held still.
struct ConnectionAnnouncer {
    enum Phase: Equatable, Sendable {
        case idle, connecting, checking, unverified, waiting, picture, viewOnly
        case retrying, failed, wrongMac
    }

    struct Snapshot: Equatable, Sendable {
        var phase: Phase
        var attempt = 0
        /// The hold card is up. It speaks for itself and hides the controls.
        var held = false
    }

    enum Message: CaseIterable, Equatable, Sendable {
        case connecting, checking, unverified, waiting, pictureReady, viewOnly, verified
        case lost, unreachable, stillTrying, reconnected, failed, wrongMac, disconnected

        func text(_ name: String) -> String {
            switch self {
            case .connecting: String(localized: "Connecting to \(name)")
            case .checking: String(localized: "Checking this is your Mac…")
            case .unverified: String(localized: "Couldn’t verify this Mac.")
            case .waiting: String(localized: "Connected. Waiting for the picture.")
            case .pictureReady: String(localized: "Picture ready.")
            case .viewOnly: String(localized: "View only. Input stays off until this Mac is verified.")
            case .verified: String(localized: "Verified Mac")
            case .lost: String(localized: "Connection lost. Trying again.")
            case .unreachable: String(localized: "Couldn’t connect to \(name). Trying again.")
            case .stillTrying: String(localized: "Still trying to reconnect to \(name).")
            case .reconnected: String(localized: "Reconnected. Picture ready.")
            case .failed: String(localized: "Couldn’t connect to \(name).")
            case .wrongMac: String(localized: "This isn’t your paired Mac.")
            case .disconnected: String(localized: "Disconnected from \(name).")
            }
        }
    }

    enum Focus: Equatable, Sendable { case card, controls }

    /// `focus == .card` puts VoiceOver on a headline that reads this message,
    /// so the view must not speak it as well.
    struct Announcement: Equatable, Sendable {
        let message: Message
        var focus: Focus?
        var urgent = false
    }

    static let settleTime: TimeInterval = 0.5
    /// Changing displays clears the picture briefly. That is not news.
    static let shortGap: TimeInterval = 1

    private var current: Snapshot?
    private var changed: TimeInterval = 0
    private var settled: Snapshot?
    private var everConnected = false
    private var hadPicture = false
    private var saidWaiting = false
    private var pictureLost: TimeInterval?
    private var outage = false
    private var saidOutage = false
    private var saidStillTrying = false
    /// The loss of a connection was spoken and no picture has followed yet.
    private var recovering = false

    mutating func observe(_ snapshot: Snapshot, at now: TimeInterval) {
        guard snapshot != current else { return }
        let previous = current?.phase
        current = snapshot
        changed = now
        if previous == .picture, snapshot.phase != .picture { pictureLost = now }
        switch snapshot.phase {
        case .retrying:
            outage = true
            fallthrough
        case .connecting, .failed, .wrongMac, .idle:
            hadPicture = false
            saidWaiting = false
        case .checking, .unverified, .waiting, .picture, .viewOnly:
            everConnected = true
        }
    }

    /// Call when nothing has changed for `settleTime`. Returns at most one
    /// announcement for a state, however often it is called.
    mutating func settle(at now: TimeInterval) -> Announcement? {
        guard let current, current != settled, now - changed >= Self.settleTime - 0.001 else { return nil }
        let before = settled?.phase
        let released = settled?.held == true && before == current.phase
        settled = current
        let fresh = before != current.phase
        switch current.phase {
        case .checking, .unverified, .waiting, .viewOnly:
            // Connected and held, so the next loss is a new one even if no
            // picture came in between.
            (outage, saidOutage, saidStillTrying) = (false, false, false)
        default: break
        }
        switch current.phase {
        case .idle:
            return nil
        case .connecting, .retrying:
            guard outage else { return fresh ? .init(message: .connecting, focus: .card) : nil }
            if !saidOutage {
                saidOutage = true
                recovering = everConnected
                return .init(message: everConnected ? .lost : .unreachable, focus: .card, urgent: true)
            }
            guard current.attempt >= 5, !saidStillTrying else { return nil }
            saidStillTrying = true
            return .init(message: .stillTrying)
        case .checking:
            return fresh ? .init(message: .checking) : nil
        case .unverified:
            return fresh ? .init(message: .unverified, focus: .card, urgent: true) : nil
        case .waiting:
            guard !hadPicture, !saidWaiting else { return nil }
            saidWaiting = true
            return .init(message: .waiting)
        case .viewOnly:
            if current.held { return nil }
            return fresh ? .init(message: .viewOnly, focus: .controls) : nil
        case .picture:
            defer {
                hadPicture = true
                pictureLost = nil
                recovering = false
                (outage, saidOutage, saidStillTrying) = (false, false, false)
            }
            // Resume is the person's own act, so its end is not news either.
            if current.held || released { return nil }
            if before == .viewOnly { return .init(message: .verified) }
            if recovering { return .init(message: .reconnected, focus: .controls) }
            if let pictureLost, changed - pictureLost <= Self.shortGap { return nil }
            return .init(message: .pictureReady, focus: .controls)
        case .failed, .wrongMac:
            recovering = false
            (outage, saidOutage, saidStillTrying) = (false, false, false)
            guard fresh else { return nil }
            return .init(message: current.phase == .wrongMac ? .wrongMac : .failed, focus: .card, urgent: true)
        }
    }

    /// The app came back from the background. Say where things stand, once.
    mutating func resume() {
        let connected = everConnected
        self = Self()
        everConnected = connected
    }
}
