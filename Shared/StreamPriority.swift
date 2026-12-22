import CoreGraphics
import Foundation

struct StreamSettings: Equatable, Sendable {
    var fps: UInt32
    var bitrateKbps: UInt32
    /// Longest edge in pixels. 0 asks for the display's own size.
    var maxDimension: UInt32
}

/// What to favor when the connection can't carry everything. The engine still
/// lowers bitrate and size by its own rules, so this only biases the outcome.
/// A trial: nothing offers it without the launch argument.
enum StreamPriority: String, CaseIterable, Identifiable, Sendable {
    case automatic, text, motion

    static let launchArgument = "--stream-priority-trial"
    static func isTrial(_ arguments: [String] = ProcessInfo.processInfo.arguments) -> Bool {
        arguments.contains(launchArgument)
    }

    var id: Self { self }

    var title: String {
        switch self {
        case .automatic: String(localized: "Automatic")
        case .text: String(localized: "Readable text")
        case .motion: String(localized: "Smoother motion")
        }
    }

    func settings(for user: StreamSettings) -> StreamSettings {
        var settings = user
        switch self {
        case .automatic: break
        case .text: settings.fps = min(user.fps, 20)
        case .motion:
            settings.fps = max(user.fps, 30)
            settings.maxDimension = user.maxDimension == 0 ? 1280 : min(user.maxDimension, 1280)
        }
        return settings
    }

    /// What is on the glass, not what was asked for. nil without a picture.
    func detail(picture: CGSize, fps: Int) -> String? {
        guard picture.width > 0, picture.height > 0 else { return nil }
        let size = "\(Int(picture.width)) × \(Int(picture.height))"
        switch self {
        case .automatic: return nil
        case .text: return String(localized: "Text · \(size) · \(fps) fps")
        case .motion: return String(localized: "Motion · \(size) · \(fps) fps")
        }
    }

    /// Whether the connection made the picture smaller than this choice asks
    /// for. A display that is smaller anyway doesn't count, and an unknown one
    /// makes no claim.
    static func isReduced(picture: CGSize, requested: UInt32, display: CGSize?) -> Bool {
        guard let display, picture.width > 0, picture.height > 0 else { return false }
        let edge = max(display.width, display.height)
        let expected = requested == 0 ? edge : min(edge, CGFloat(requested))
        return max(picture.width, picture.height) < expected * 0.98
    }
}

/// One viewer session's choice. Never stored: a new session is Automatic.
struct StreamPrioritySession {
    private(set) var choice = StreamPriority.automatic
    /// This connection's first Welcome arrived. It has the Mac's own settings.
    private(set) var welcomed = false
    /// The engine still runs a preset on this connection. While a new choice
    /// waits for the Mac's answer, that is the previous one.
    private(set) var inForce = false
    /// The choice reached the engine on this connection.
    private var applied = false
    private var sent: [StreamSettings] = []

    mutating func choose(_ next: StreamPriority) {
        choice = next
        applied = false
    }

    /// A new connection starts with the Mac's own settings again.
    mutating func connected() {
        welcomed = false
        inForce = false
        applied = false
        sent = []
    }

    /// The engine got the person's settings back.
    mutating func restored() { inForce = false }

    /// Whether this Welcome may replace the stored settings. Only the echo of a
    /// preset may not, and it can still arrive after the return to Automatic.
    /// Anything else is a real change, also while a preset is chosen.
    mutating func stores(fps: UInt32, maxDimension: UInt32) -> Bool {
        welcomed = true
        return !sent.contains { $0.fps == fps && $0.maxDimension == maxDimension }
    }

    /// Whether to send this preset: once per choice and connection.
    mutating func sends(_ preset: StreamSettings) -> Bool {
        guard choice != .automatic, !applied else { return false }
        applied = true
        inForce = true
        sent.append(preset)
        return true
    }
}

/// Feature packet, both ways. The viewer names what it is about to ask the
/// engine for. The Mac repeats it once it knows not to save that.
struct StreamPriorityMessage: Codable, Equatable, Sendable {
    static let feature = "stream-priority"
    var active: Bool
    var fps: UInt32?
    var maxDimension: UInt32?
}

/// How evenly pictures reached the screen, from the times they were shown.
struct FrameGaps: Equatable, Sendable {
    let count: Int
    /// Seconds between one picture and the next, nearest rank.
    let p50: Double
    let p95: Double
    let longest: Double

    init?(presented times: [TimeInterval]) {
        let times = times.sorted()
        let gaps = zip(times.dropFirst(), times).map(-).sorted()
        guard let last = gaps.last else { return nil }
        func rank(_ share: Double) -> Double { gaps[max(0, Int((share * Double(gaps.count)).rounded(.up)) - 1)] }
        count = gaps.count
        p50 = rank(0.5)
        p95 = rank(0.95)
        longest = last
    }
}
