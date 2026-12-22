import CoreGraphics
import Foundation

/// What someone was looking at before following a hint to another display.
struct ViewerSpot: Equatable, Sendable {
    let display: UInt32
    let scale: CGFloat
    let offset: CGPoint
    let canvas: CGSize
    let bounds: CGSize
}

/// Points at the display that holds the Mac's focused window when the viewer
/// shows another one, and remembers the way back. Never moves anything itself.
struct DisplayHint: Equatable {
    static let delay = Duration.milliseconds(1200)

    struct Scene: Equatable {
        var viewing: UInt32?
        var focused: UInt32?
        var displays: [UInt32] = []
        var enabled = false
    }

    private(set) var suggestion: UInt32?
    private(set) var back: ViewerSpot?
    /// Set after Back until the first picture of that display arrives.
    private(set) var returning: ViewerSpot?
    private(set) var scene = Scene()
    private var candidate: UInt32?
    private var since: ContinuousClock.Instant?
    private var dismissed: UInt32?
    private var visited: UInt32?

    /// When to ask again, while a focus change is still settling.
    var due: ContinuousClock.Instant? { suggestion == nil ? since.map { $0 + Self.delay } : nil }

    mutating func update(_ next: Scene, now: ContinuousClock.Instant) {
        // An empty list means the stream ended, which also ends the way back.
        if next.displays.isEmpty {
            back = nil
            returning = nil
            visited = nil
        }
        if back != nil, next.viewing != visited { back = nil }
        if let spot = returning, next.viewing != spot.display { returning = nil }
        scene = next
        if let focused = next.focused, focused == next.viewing || focused != dismissed { dismissed = nil }

        var wanted: UInt32?
        if next.enabled, let viewing = next.viewing, let focused = next.focused, focused != viewing,
           next.displays.contains(viewing), next.displays.contains(focused),
           focused != dismissed, focused != back?.display {
            wanted = focused
        }
        if wanted != candidate {
            candidate = wanted
            since = wanted == nil ? nil : now
            suggestion = nil
        }
        if let wanted, let since, now >= since + Self.delay { suggestion = wanted }
    }

    mutating func dismiss() {
        dismissed = suggestion ?? dismissed
        settle()
    }

    /// The display to show, or nil if the hint is out of date. A second hint
    /// keeps the original way back.
    mutating func follow(from spot: ViewerSpot) -> UInt32? {
        guard let target = suggestion, scene.displays.contains(target), spot.display == scene.viewing else { return nil }
        if back == nil { back = spot }
        returning = nil
        visited = target
        scene.viewing = target
        settle()
        return target
    }

    /// Going back is also an answer to the hint, so do not repeat it at once.
    mutating func goBack() -> ViewerSpot? {
        guard let spot = back else { return nil }
        back = nil
        visited = nil
        settle()
        guard scene.displays.contains(spot.display) else { return nil }
        dismissed = scene.focused == spot.display ? nil : scene.focused
        scene.viewing = spot.display
        returning = spot
        return spot
    }

    mutating func arrived() { returning = nil }

    private mutating func settle() {
        candidate = nil
        since = nil
        suggestion = nil
    }

    /// Tell two displays with one name apart by size, and number unnamed ones
    /// by their place in the list.
    static func label(for id: UInt32, in displays: [(id: UInt32, name: String, width: Int, height: Int)]) -> String? {
        guard let index = displays.firstIndex(where: { $0.id == id }) else { return nil }
        let display = displays[index]
        guard !display.name.isEmpty else { return String(localized: "Display \(UInt32(index + 1))") }
        guard displays.filter({ $0.name == display.name }).count > 1 else { return display.name }
        return "\(display.name) · \(display.width) × \(display.height)"
    }
}
