import Foundation

/// The one draft whose delivery isn't settled, in memory only. It has no way
/// to send, so nothing here can repeat a draft. Every send needs a new tap.
struct PendingSubmission: Equatable {
    enum State: Equatable {
        case sending
        case known(ReviewedInput.Result)
        /// The Mac kept its records and has none for this id.
        case notReceived
        case unknown

        /// Whether dictation history treats the draft as sent text. A refused or
        /// partly typed draft is still in the person's hands.
        var countsAsSent: Bool {
            switch self {
            case .unknown: true
            case .known(let result): [.typed, .typedWithReturn, .typedNoReturn].contains(result.outcome)
            case .sending, .notReceived: false
            }
        }
    }

    struct Item: Equatable {
        let id: UUID
        /// The paired address. Another Mac is never asked about this draft.
        let host: String
        /// Nil on the older path, where the Mac never confirms typed text.
        let epoch: UUID?
        let text: String
        let returnKey: Bool
        let date: ContinuousClock.Instant
        fileprivate(set) var state = State.sending
        fileprivate(set) var replies = 0
    }

    private(set) var item: Item?

    var unresolved: Bool { item?.state == .unknown }

    /// The caller asks before it replaces an unresolved draft.
    mutating func sent(id: UUID, host: String, epoch: UUID?, text: String, returnKey: Bool,
                       now: ContinuousClock.Instant = .now) {
        item = Item(id: id, host: host, epoch: epoch, text: text, returnKey: returnKey, date: now)
    }

    /// Late answers count. A result for any other id does not.
    mutating func result(_ id: UUID, epoch: UUID, _ value: ReviewedInput.Result) {
        guard item?.id == id, item?.epoch == epoch else { return }
        item?.state = .known(value)
    }

    mutating func timedOut(_ id: UUID) {
        if item?.id == id, item?.state == .sending { item?.state = .unknown }
    }

    mutating func detached() {
        if item?.state == .sending { item?.state = .unknown }
    }

    /// The question to ask after reattaching, or nil when no answer could help.
    func question(host: String) -> ReviewedInput.Request? {
        guard let item, item.state == .unknown, item.epoch != nil, item.host == host else { return nil }
        return .query(id: item.id)
    }

    /// The Mac keeps outcomes for two minutes. Within 90 seconds and the same
    /// epoch, no record means the request never arrived. Otherwise it means nothing.
    mutating func noRecord(_ id: UUID, epoch: UUID, now: ContinuousClock.Instant = .now) {
        guard let item, item.id == id, item.epoch == epoch, item.state == .unknown,
              item.date.duration(to: now) < .seconds(90) else { return }
        self.item?.state = .notReceived
    }

    /// Older path only. Any reply can answer a ping from before the send. The
    /// second one can't, so the link was up afterwards. It proves nothing more.
    mutating func hostReplied() {
        guard item?.epoch == nil, item?.state == .sending else { return }
        item?.replies += 1
        if let replies = item?.replies, replies >= 2 { item = nil }
    }

    /// Settled, replaced by the person, or the session is over.
    mutating func clear() { item = nil }
}
