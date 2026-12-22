import Foundation

// Payloads for the three features that read or act through Accessibility on
// the Mac. The Mac resolves every token again before it acts on one.

enum MenuSearchMessage {
    static let feature = "menu-search"
    static let maximumResults = 40

    /// Nil when there is too little to search for, or too much.
    static func query(_ text: String) -> String? {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (2...64).contains(query.count) && query.utf8.count <= 256 ? query : nil
    }

    enum Request: Codable, Equatable, Sendable {
        case search(id: UUID, query: String)
        case run(id: UUID, token: UUID)

        /// Changes something on the Mac, so it needs a Mac that takes input.
        var acts: Bool { if case .run = self { true } else { false } }
    }

    enum Reply: Codable, Equatable, Sendable {
        /// Follows the option on the Mac while the viewer is attached.
        case offered(Bool)
        case results(id: UUID, bundleID: String, items: [Item], truncated: Bool)
        case unavailable(id: UUID)
        case ran(id: UUID, outcome: Outcome)
    }

    struct Item: Codable, Equatable, Sendable {
        let token: UUID
        let path: [String]
        let enabled: Bool
        /// Already runnable without a confirmation in the fixed command list.
        let curated: Bool
    }

    enum Outcome: String, Codable, Sendable { case done, stale, unavailable, unconfirmed }
}

/// Counts and outcomes only. No payload here has a field for text.
enum TextSelectionMessage {
    static let feature = "text-selection"

    enum Edge: String, Codable, Sendable { case start, end }
    enum Unit: String, Codable, Sendable { case character, word }

    enum Request: Codable, Equatable, Sendable {
        case begin(id: UUID)
        case adjust(id: UUID, token: UUID, sequence: Int, edge: Edge, unit: Unit, forward: Bool)
        case end(token: UUID)

        var acts: Bool { if case .adjust = self { true } else { false } }
    }

    enum Outcome: String, Codable, Sendable {
        case ready, moved
        /// The step would leave the text, or empty the selection.
        case limit
        case noSelection, selectionChanged, fieldChanged
        case unsupported, unavailable, mismatch
    }

    struct State: Codable, Equatable, Sendable {
        let id: UUID
        /// Nil once this field can't be adjusted any more.
        let token: UUID?
        let sequence: Int
        /// Whole characters as a person counts them. Nil for a very long selection.
        let count: Int?
        let outcome: Outcome
    }
}

enum NearbyControlsMessage {
    static let feature = "nearby-controls"
    static let maximumItems = 9

    enum Request: Codable, Equatable, Sendable {
        /// Both are 0...1 across the display. Nil means the Mac's own pointer.
        case find(id: UUID, displayID: UInt32, x: Double?, y: Double?)
        case press(id: UUID, token: UUID)

        var acts: Bool { if case .press = self { true } else { false } }
    }

    enum Reply: Codable, Equatable, Sendable {
        case offered(Bool)
        /// `unlisted` counts controls without a usable name.
        case found(id: UUID, items: [Item], unlisted: Int, truncated: Bool)
        case unavailable(id: UUID)
        case pointerElsewhere(id: UUID)
        case pressed(id: UUID, outcome: Outcome)
    }

    enum Kind: String, Codable, Sendable { case button, checkbox, radio, popUp, menuButton, link, tab }

    struct Item: Codable, Equatable, Sendable {
        let token: UUID
        let name: String
        let kind: Kind
        // Fractions of the display, from its top left corner.
        let x, y, w, h: Double
    }

    enum Outcome: String, Codable, Sendable { case done, changed, expired, unavailable, unconfirmed }
}
