import Foundation

/// Payloads for text that the Mac checks and types itself. The viewer proposes,
/// FastPort Host decides. Nothing here grants permission to type.
enum ReviewedInput {
    static let feature = "reviewed-input"
    /// The same limit as the older single-datagram path.
    static let maximumBytes = 1_100

    enum Request: Codable, Equatable, Sendable {
        case bind(id: UUID)
        case send(id: UUID, token: UUID, text: String, returnKey: Bool)
        /// Asks what happened to an earlier id. Never carries or repeats text.
        case query(id: UUID)
    }

    /// `epoch` changes when the host app restarts or access is revoked. An
    /// answer from another epoch says nothing about an earlier send.
    enum Reply: Codable, Equatable, Sendable {
        case target(id: UUID, epoch: UUID, token: UUID?, appName: String, windowTitle: String, reason: Refusal?)
        case result(id: UUID, epoch: UUID, result: Result)
        case noRecord(id: UUID, epoch: UUID)
    }

    /// Why nothing was typed.
    enum Refusal: String, Codable, Equatable, Sendable, CaseIterable {
        case changed, targetLost, secure, unsupported, permission
        /// The app is still in front but didn't answer the check in time.
        case unverified
        /// An earlier send is still being typed.
        case busy
        /// Control characters or an invalid size.
        case invalidText
    }

    enum Outcome: Codable, Equatable, Sendable {
        case typed, typedWithReturn, typedNoReturn, stopped
        case refused(Refusal)
    }

    struct Result: Codable, Equatable, Sendable {
        let outcome: Outcome
        /// Characters whose key events were posted. An app may still ignore them.
        var typed = 0
        var total = 0
    }

    /// Tab and line breaks become real key presses. Other control characters
    /// have no dependable key event, so refuse the draft rather than alter it.
    static func canType(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= maximumBytes && text.unicodeScalars.allSatisfy {
            $0.properties.generalCategory != .control || $0 == "\t" || $0 == "\n" || $0 == "\r"
        }
    }
}
