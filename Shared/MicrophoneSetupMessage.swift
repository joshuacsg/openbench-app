import Foundation

/// How far the optional FastPort Microphone driver is set up on the Mac.
enum MicrophoneSetupState: String, CaseIterable, Sendable {
    case missing     // No driver file
    case restart     // Installed since the Mac started, not loaded yet
    case notLoaded   // There before the Mac started, still not loaded
    case untested    // Loaded, and nobody has checked that it accepts this host
    case rejected    // Loaded, but it refused a test session
    case update      // Works, but differs from the one in the app
    case ready       // Loaded and it accepted a test session

    /// The driver itself still decides. This only avoids offering a dead switch.
    var allowsSharing: Bool { self == .untested || self == .update || self == .ready }
}

/// Mac to viewer only. The phone cannot start an installation.
struct MicrophoneSetupStatus: Codable, Equatable, Sendable {
    static let name = "microphone-setup"
    var state: String
}
