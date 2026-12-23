import CoreGraphics
import Foundation

/// Moves the paired link from one viewer to another. An older viewer or Mac
/// never sees these: the Mac only offers it when both ends can do it.
enum Handoff {
    static let feature = "handoff"

    enum Refusal: String, Codable, Sendable {
        case declined, noAnswer, anotherRequest, interrupted, unavailable
    }

    enum FromViewer: Codable, Equatable, Sendable {
        /// The attached viewer says who it is, so that it can be asked.
        case here(id: UUID, proof: DeviceProof)
        /// From a viewer that isn't attached. `returning` only takes back a
        /// place that the Mac kept, and never prompts anyone.
        case ask(id: UUID, proof: DeviceProof, returning: Bool)
        case answer(id: UUID, accept: Bool, view: HandoffView?)
        case cancel(id: UUID)
    }

    enum FromMac: Codable, Equatable, Sendable {
        case identify
        case prompt(id: UUID, name: String, code: String, isNew: Bool)
        /// The question is settled or withdrawn. Take the prompt away.
        case settled(id: UUID)
        case waiting(id: UUID, code: String)
        case refused(id: UUID, reason: Refusal)
        /// Attach now, on this link.
        case enter(id: UUID, view: HandoffView?)
        /// To the device that handed over, or as the answer to `returning` if
        /// its link broke before it heard this.
        case moved(name: String)
    }
}

/// What was on screen, as fractions of the display, so that it fits any screen.
struct HandoffView: Codable, Equatable, Sendable {
    var display: UInt32
    var x = 0.0, y = 0.0, width = 1.0, height = 1.0

    var isValid: Bool {
        [x, y, width, height].allSatisfy { $0.isFinite && (0...1).contains($0) }
            && width >= 0.01 && height >= 0.01 && x + width <= 1.001 && y + height <= 1.001
    }
}

extension HandoffView {
    /// `zoomed` is the whole display at the current zoom. `offset` moves its
    /// centre away from the middle of the picture area.
    init?(display: UInt32, zoomed: CGSize, offset: CGPoint, picture: CGSize) {
        func axis(_ whole: CGFloat, _ part: CGFloat, _ offset: CGFloat) -> (start: Double, length: Double) {
            guard whole > part else { return (0, 1) }
            let length = part / whole
            return (min(1 - length, max(0, ((whole - part) / 2 - offset) / whole)), length)
        }
        guard zoomed.width > 0, zoomed.height > 0, picture.width > 0, picture.height > 0 else { return nil }
        let across = axis(zoomed.width, picture.width, offset.x)
        let down = axis(zoomed.height, picture.height, offset.y)
        self.init(display: display, x: across.start, y: down.start, width: across.length, height: down.length)
        guard isValid else { return nil }
    }

    /// The zoom and offset that show all of the region, centred, on a screen of
    /// another shape. `fitted` is the whole display without zoom.
    func placement(fitted: CGSize, picture: CGSize) -> (scale: CGFloat, offset: CGPoint) {
        guard isValid, fitted.width > 0, fitted.height > 0 else { return (1, .zero) }
        let scale = max(1, min(picture.width / (width * fitted.width), picture.height / (height * fitted.height)))
        return (scale, CGPoint(x: (0.5 - x - width / 2) * fitted.width * scale,
                               y: (0.5 - y - height / 2) * fitted.height * scale))
    }
}
