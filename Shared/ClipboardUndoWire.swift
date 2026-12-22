import Foundation

/// Lets the viewer undo its own Copy to Mac. No case can carry clipboard text.
enum ClipboardUndoWire {
    static let feature = "clipboard-undo"

    enum Request: Codable, Equatable, Sendable {
        case restore(id: UUID)
    }

    enum Reply: Codable, Equatable, Sendable {
        case offer(id: UUID, seconds: Int)
        case withdrawn(id: UUID)
        case result(id: UUID, outcome: Outcome)
    }

    enum Outcome: String, Codable, Equatable, Sendable {
        case restored, newerCopy, expired, failed

        var message: String {
            switch self {
            case .restored: String(localized: "Previous clipboard restored.")
            case .newerCopy: String(localized: "Something newer was copied on the Mac, so nothing was changed.")
            case .expired: String(localized: "The previous clipboard is no longer available.")
            case .failed: String(localized: "The Mac couldn’t restore the previous text.")
            }
        }
    }
}
