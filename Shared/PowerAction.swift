import Foundation

/// What a paired viewer may ask a Mac to do to itself.
enum PowerAction: String, Codable, CaseIterable, Sendable { case lock, sleep }

/// Asking takes two steps. The Mac hands out a ticket that works once and only
/// for a few seconds of its own time, so a request that was delayed on the way
/// can't lock or sleep the Mac later, and no clocks are compared.
enum PowerWire {
    static let feature = "power-actions"

    enum Request: Codable, Equatable, Sendable {
        case list
        /// Does nothing yet. The answer is a ticket or a refusal.
        case ask(id: UUID, action: PowerAction)
        case run(id: UUID, ticket: UUID)
    }

    enum Reply: Codable, Equatable, Sendable {
        /// Names, so that an older viewer can skip an action it doesn't know.
        case allowed(names: [String])
        case ticket(id: UUID, ticket: UUID)
        case state(id: UUID, state: State)
    }

    enum State: String, Codable, Equatable, Sendable {
        /// The Mac was told to. That is not proof that it did.
        case requested
        /// macOS reports that the screen is locked.
        case confirmed
        /// The lock was not confirmed in time, or the Mac stayed awake.
        case failed
        // Nothing was done:
        case refused, tooSoon, expired
    }
}
