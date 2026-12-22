import Foundation

/// Why the Mac's screens are visible again, or why they could not be covered.
/// Carried as text so an older viewer can ignore a reason it does not know.
enum ScreenCoverReason: String, CaseIterable, Sendable {
    // Restored
    case local, displaysChanged, sleep, session, timeLimit, picture, turnedOff
    // Refused
    case notAllowed, accessibility, notShowing, noScreens, failed, wait
}

enum ScreenCoverMessage {
    static let name = "screen-cover"
}

/// Viewer to Mac.
struct ScreenCoverRequest: Codable, Equatable, Sendable {
    var dark: Bool
}

/// Mac to viewer. `allowed` is the owner's choice on the Mac. `ready` means
/// every viewer's picture comes from the temporary display.
struct ScreenCoverState: Codable, Equatable, Sendable {
    var allowed = false
    var ready = false
    var dark = false
    var screens = 0
    var reason: String?
}
