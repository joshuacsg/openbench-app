import Foundation

// Shared by the two applications only. No host identifiers, free-form
// commands, or keyboard payloads cross the device boundary.
enum WatchAction: String, Codable, CaseIterable {
    case previousSlide, nextSlide, missionControl
}

enum WatchRequest: Codable {
    case status
    case run(WatchAction, ticket: UUID, sent: Date)
}

struct WatchResponse: Codable {
    enum State: String, Codable {
        case unavailable, disconnected, multipleSessions, controlsOff, ready
    }

    let state: State
    var ticket: UUID?
    var actions: Set<WatchAction> = []
    var accepted: Bool?
}

// A new grant invalidates every button rendered against the old one.
// Consume before calling out to app code, including when that code declines.
struct WatchGrant {
    private(set) var ticket = UUID()
    let actions: Set<WatchAction>

    mutating func consume(_ action: WatchAction, ticket: UUID, sent: Date, now: Date) -> Bool {
        guard self.ticket == ticket, actions.contains(action),
              (-1...3).contains(now.timeIntervalSince(sent)) else { return false }
        self.ticket = UUID()
        return true
    }
}
