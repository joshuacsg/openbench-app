import Foundation
import ImageIO
import UniformTypeIdentifiers

// Shared by the two applications only. No host identifiers, free-form
// commands, or keyboard payloads cross the device boundary.
enum WatchAction: String, Codable, CaseIterable {
    case previousSlide, nextSlide, missionControl
}

enum WatchRequest: Codable {
    case status
    case run(WatchAction, ticket: UUID, sent: Date)
    case look(ticket: UUID, sent: Date)
}

struct WatchResponse: Codable {
    enum State: String, Codable {
        case unavailable, disconnected, multipleSessions, controlsOff, ready
    }

    let state: State
    var ticket: UUID?
    var actions: Set<WatchAction> = []
    var accepted: Bool?
    // Absent on older phones and whenever the session has no preview provider.
    var canLook: Bool?
}

// Only an interactive Look reply can carry pixels. Keep status and controls
// independently decodable, with no image field to retain or re-send.
struct WatchLookReply: Codable {
    let status: WatchResponse
    let jpeg: Data?

    static let maxBytes = 32 * 1024
    static let lifetime: Duration = .seconds(3)

    static func image(from jpeg: Data) -> CGImage? {
        guard jpeg.count <= maxBytes, jpeg.starts(with: [0xff, 0xd8]),
              jpeg.suffix(2).elementsEqual([0xff, 0xd9]),
              let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              CGImageSourceGetType(source) == UTType.jpeg.identifier as CFString,
              CGImageSourceGetCount(source) == 1,
              CGImageSourceGetStatus(source) == .statusComplete else { return nil }
        // Bound the decoded footprint too, even for a very compressible JPEG.
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 512,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

// A new grant invalidates every button rendered against the old one.
// Consume before calling out to app code, including when that code declines.
struct WatchGrant {
    private(set) var ticket = UUID()
    let actions: Set<WatchAction>
    let canLook: Bool

    init(actions: Set<WatchAction>, canLook: Bool = false) {
        self.actions = actions
        self.canLook = canLook && !actions.isEmpty
    }

    mutating func consume(_ action: WatchAction, ticket: UUID, sent: Date, now: Date) -> Bool {
        actions.contains(action) && consume(ticket: ticket, sent: sent, now: now)
    }

    mutating func consumeLook(ticket: UUID, sent: Date, now: Date) -> Bool {
        canLook && consume(ticket: ticket, sent: sent, now: now)
    }

    static func isFresh(sent: Date, now: Date) -> Bool {
        (-1...3).contains(now.timeIntervalSince(sent))
    }

    private mutating func consume(ticket: UUID, sent: Date, now: Date) -> Bool {
        guard self.ticket == ticket, Self.isFresh(sent: sent, now: now) else { return false }
        self.ticket = UUID()
        return true
    }
}
