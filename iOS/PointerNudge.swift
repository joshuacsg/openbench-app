import Combine
import Foundation

/// The engine turns canvas pixels into Mac points with
/// `round(pixel * points / pixels + offset)`. A picture with at least one pixel
/// per point can therefore address every point; a smaller one cannot.
struct PointStep: Equatable {
    struct Axis: Equatable {
        let origin: Int
        let pixels: Int
        let points: Double

        var pixelsPerPoint: Double { Double(pixels) / points }
        private var last: Int { max(0, Int(points.rounded()) - 1) }

        func contains(_ pixel: Int) -> Bool { (origin..<origin + pixels).contains(pixel) }

        func point(at pixel: Int) -> Int { clamp((Double(pixel - origin) / pixelsPerPoint).rounded()) }

        func pixel(for point: Int) -> Int {
            origin + min(pixels - 1, Int((Double(point) * pixelsPerPoint).rounded()))
        }

        func clamp(_ point: Double) -> Int { Int(min(Double(last), max(0, point))) }
    }

    struct Display {
        var id: UInt32
        var width: Int
        var height: Int
        var scale: Double?
    }

    struct Region {
        var id: UInt32
        var x = 0
        var y = 0
        var width: Int
        var height: Int
    }

    let x: Axis
    let y: Axis

    var available: Bool { x.pixelsPerPoint >= 1 && y.pixelsPerPoint >= 1 }

    func contains(_ pixel: SIMD2<Int32>) -> Bool { x.contains(Int(pixel.x)) && y.contains(Int(pixel.y)) }

    private init?(_ region: Region, on display: Display) {
        guard let scale = display.scale, scale > 0, display.width > 0, display.height > 0,
              region.width > 0, region.height > 0 else { return nil }
        x = Axis(origin: region.x, pixels: region.width, points: Double(display.width) / scale)
        y = Axis(origin: region.y, pixels: region.height, points: Double(display.height) / scale)
        // The picture keeps the display's shape. A mismatch means it still
        // shows the previous display.
        guard abs(x.pixelsPerPoint / y.pixelsPerPoint - 1) < 0.03 else { return nil }
    }

    /// One entry per display in the picture. Empty when the Mac did not say
    /// which display this is or how it is scaled.
    static func steps(canvas: Region, layout: [Region], displays: [Display], active: UInt32?) -> [PointStep] {
        if layout.count > 1 {
            let steps = layout.compactMap { region in
                displays.first { $0.id == region.id }.flatMap { PointStep(region, on: $0) }
            }
            return steps.count == layout.count ? steps : []
        }
        let matching = displays.filter { $0.width == canvas.width && $0.height == canvas.height }
        let display = displays.first { $0.id == active }
            ?? (displays.count == 1 ? displays[0] : nil)
            ?? (matching.count == 1 ? matching[0] : nil)
        return [display.flatMap { PointStep(canvas, on: $0) }].compactMap { $0 }
    }
}

/// Moves the Mac pointer one Mac point at a time. Absolute moves carry the
/// target, because the engine scales relative ones like positions.
@MainActor
final class PointerNudge: ObservableObject {
    enum Direction: Int, CaseIterable { case up, down, left, right }
    enum Availability: Equatable { case ready, unknownScale, tooSmall }

    @Published private(set) var isOpen = false
    @Published private(set) var availability = Availability.unknownScale

    /// Shows the crosshair and tells the other surfaces, in canvas pixels.
    var onMove: ((SIMD2<Int32>) -> Void)?
    /// A step that reached the Mac, for haptics. Not called at an edge.
    var onStep: (() -> Void)?
    /// About to move or press. A page that still glides must stop first.
    var willAct: (() -> Void)?
    var sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    private var steps: [PointStep] = []
    private weak var input: InputManager?
    /// The exact point behind the last pixel sent. Pixels round, points do not.
    private var retained: (step: PointStep, x: Int, y: Int, pixel: SIMD2<Int32>)?
    private var repeating: Task<Void, Never>?

    func configure(_ steps: [PointStep]) {
        guard steps != self.steps else { return }
        self.steps = steps
        retained = nil
        let next: Availability = steps.isEmpty ? .unknownScale
            : (steps.allSatisfy(\.available) ? .ready : .tooSmall)
        if availability != next { availability = next }
    }

    /// Start where the pointer already is, or put it at `center` if nothing
    /// was sent yet, so that the crosshair never shows a guess.
    func open(on input: InputManager, center: SIMD2<Int32>) {
        guard !isOpen, input.sendControl != nil else { return }
        self.input = input
        retained = nil
        isOpen = true
        if let last = input.lastMove {
            onMove?(last)
        } else {
            send(center)
        }
    }

    func close() {
        endRepeat()
        retained = nil
        if isOpen { isOpen = false }
    }

    @discardableResult
    func step(_ direction: Direction) -> Bool {
        guard isOpen, availability == .ready, let input, let pixel = input.lastMove else { return false }
        let start: (step: PointStep, x: Int, y: Int)
        if let retained, retained.pixel == pixel {
            start = (retained.step, retained.x, retained.y)
        } else {
            guard let step = steps.first(where: { $0.contains(pixel) }) ?? steps.first else { return false }
            start = (step, step.x.point(at: Int(pixel.x)), step.y.point(at: Int(pixel.y)))
        }
        let dx = direction == .left ? -1 : (direction == .right ? 1 : 0)
        let dy = direction == .up ? -1 : (direction == .down ? 1 : 0)
        let x = start.step.x.clamp(Double(start.x + dx)), y = start.step.y.clamp(Double(start.y + dy))
        guard x != start.x || y != start.y else { return false }
        willAct?()
        let target = SIMD2(Int32(start.step.x.pixel(for: x)), Int32(start.step.y.pixel(for: y)))
        send(target)
        retained = (start.step, x, y, target)
        onStep?()
        return true
    }

    /// The first step is immediate. Holding repeats it after 400 ms.
    func press(_ direction: Direction) {
        endRepeat()
        step(direction)
        guard isOpen, let route = input?.routeID else { return }
        repeating = Task { [weak self, sleep] in
            do {
                try await sleep(.milliseconds(400))
                while !Task.isCancelled {
                    guard let self, self.isOpen, self.input?.routeID == route else { return }
                    guard self.step(direction) else { return }
                    try await sleep(.milliseconds(100))
                }
            } catch { return } // Released during the delay.
        }
    }

    func endRepeat() {
        repeating?.cancel()
        repeating = nil
    }

    /// Moves are datagrams and can be lost, so place the pointer twice before
    /// pressing at exactly the same pixel.
    func click() {
        endRepeat()
        guard isOpen, let input, let pixel = input.lastMove, !input.holdsButton else { return }
        willAct?()
        input.mouseMove(x: pixel.x, y: pixel.y)
        input.mouseMove(x: pixel.x, y: pixel.y)
        input.mouseButton(0, pressed: true)
        input.mouseButton(0, pressed: false)
    }

    private func send(_ pixel: SIMD2<Int32>) {
        input?.mouseMove(x: pixel.x, y: pixel.y)
        onMove?(pixel)
    }
}
