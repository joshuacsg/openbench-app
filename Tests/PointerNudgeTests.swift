import CoreGraphics
import Foundation

/// flux-stream/src/lib.rs, build_mouse_mapping and MouseMapping::apply, in the
/// engine's own f32 arithmetic. Displays are in pixels, offsets included.
private struct EngineMap {
    struct Region {
        var canvas: (x: Int32, y: Int32, w: Int32, h: Int32)
        var scale: (x: Float, y: Float)
        var offset: (x: Float, y: Float)
    }
    var regions: [Region]

    init(_ parts: [(canvas: (Int32, Int32, Int32, Int32), width: UInt32, height: UInt32, x: Int32, y: Int32, scale: Double)]) {
        regions = parts.map { part in
            let s = Float(part.scale)
            return Region(canvas: part.canvas,
                          scale: (Float(part.width) / (Float(part.canvas.2) * s), Float(part.height) / (Float(part.canvas.3) * s)),
                          offset: (Float(part.x) / s, Float(part.y) / s))
        }
    }

    /// Swift and Rust both round halves away from zero.
    func apply(_ p: SIMD2<Int32>) -> SIMD2<Int32> {
        let r = regions.count == 1 ? regions[0] : regions.first {
            p.x >= $0.canvas.x && p.x < $0.canvas.x + $0.canvas.w && p.y >= $0.canvas.y && p.y < $0.canvas.y + $0.canvas.h
        }!
        return SIMD2(Int32((Float(p.x - r.canvas.x) * r.scale.x + r.offset.x).rounded()),
                     Int32((Float(p.y - r.canvas.y) * r.scale.y + r.offset.y).rounded()))
    }
}

@main
@MainActor
private enum PointerNudgeTests {
    static func main() async {
        testEveryPoint()
        testTooSmall()
        testUnknownScale()
        testSteps()
        testRegions()
        testClick()
        testTapAfterNudge()
        testPencilPosition()
        await testRepeat()
        testInterruption()
        print("Pointer nudge checks passed")
    }

    private static func step(_ canvas: (Int, Int), points: (Int, Int), scale: Double) -> PointStep? {
        PointStep.steps(canvas: .init(id: 0, width: canvas.0, height: canvas.1), layout: [],
                        displays: [.init(id: 1, width: Int(Double(points.0) * scale), height: Int(Double(points.1) * scale),
                                         scale: scale)], active: 1).first
    }

    /// Every point of every display lands exactly through the engine's map.
    static func testEveryPoint() {
        var points = 0, misses = 0
        for width in Array(stride(from: 960, through: 3008, by: 16)) + [1194, 1470, 1512, 1710, 1728, 2056] {
            let height = width * 5 / 8
            for scale in [1.0, 1.5, 2.0] {
                let native = (Int(Double(width) * scale), Int(Double(height) * scale))
                // The engine keeps the shape and even sizes when it scales down.
                var canvases: [(Int, Int)] = [native]
                for factor in [1.0, 1.07, 1.25, 1.333, 1.5, 1.9] where factor <= scale {
                    let w = Int(Double(width) * factor) + 1, h = Int(Double(height) * factor) + 1
                    canvases.append((w & ~1, h & ~1))
                }
                for canvas in canvases {
                    guard let step = step(canvas, points: (width, height), scale: scale), step.available else {
                        preconditionFailure("\(width) points at \(scale) in \(canvas)")
                    }
                    for offset: Int32 in [0, -1920, 1512] {
                        let map = EngineMap([((0, 0, Int32(canvas.0), Int32(canvas.1)), UInt32(native.0), UInt32(native.1),
                                              Int32(Double(offset) * scale), 0, scale)])
                        for x in 0..<width {
                            let y = min(x, height - 1)
                            let pixel = SIMD2(Int32(step.x.pixel(for: x)), Int32(step.y.pixel(for: y)))
                            points += 1
                            if map.apply(pixel) != SIMD2(Int32(x) + offset, Int32(y)) { misses += 1 }
                            precondition(step.x.point(at: Int(pixel.x)) == x && step.y.point(at: Int(pixel.y)) == y)
                            precondition(pixel.x < canvas.0 && pixel.y < canvas.1)
                        }
                    }
                }
            }
        }
        print("  \(points) points, \(misses) misses")
        precondition(misses == 0)
    }

    static func testTooSmall() {
        for canvas in [(1280, 832), (1468, 954), (640, 416)] {
            precondition(step(canvas, points: (1470, 956), scale: 2)?.available == false)
        }
        let (nudge, _, moves) = opened(canvas: (1280, 832), points: (1470, 956), scale: 2)
        precondition(nudge.availability == .tooSmall)
        precondition(PointerNudge.Direction.allCases.allSatisfy { !nudge.step($0) } && moves().count == 1)
    }

    static func testUnknownScale() {
        let canvas = PointStep.Region(id: 0, width: 1920, height: 1080)
        func steps(_ displays: [PointStep.Display], active: UInt32?) -> [PointStep] {
            PointStep.steps(canvas: canvas, layout: [], displays: displays, active: active)
        }
        let plain = PointStep.Display(id: 1, width: 1920, height: 1080, scale: 1)
        let other = PointStep.Display(id: 2, width: 2560, height: 1440, scale: 1)
        precondition(steps([], active: 1).isEmpty)
        precondition(steps([.init(id: 1, width: 1920, height: 1080, scale: nil)], active: 1).isEmpty)
        precondition(steps([plain], active: nil).count == 1, "Only one display can be on screen")
        precondition(steps([plain, other], active: nil).count == 1, "One display matches the picture")
        precondition(steps([plain, .init(id: 3, width: 1920, height: 1080, scale: 1)], active: nil).isEmpty)
        precondition(steps([plain, .init(id: 2, width: 2048, height: 1536, scale: 1)], active: 2).isEmpty,
                     "A picture with another shape still shows the previous display")
    }

    private static func opened(canvas: (Int, Int), points: (Int, Int), scale: Double, at start: SIMD2<Int32> = [800, 500])
        -> (PointerNudge, InputManager, () -> [SIMD2<Int32>]) {
        let input = InputManager(), nudge = PointerNudge(), log = Log()
        input.sendControl = { log.messages.append($0) }
        nudge.configure([step(canvas, points: points, scale: scale)].compactMap { $0 })
        nudge.open(on: input, center: start)
        precondition(nudge.isOpen)
        // The nudge holds its input weakly. The viewer keeps it alive.
        return (nudge, input, { withExtendedLifetime(input) { log.moves } })
    }

    static func testSteps() {
        let map = EngineMap([((0, 0, 1920, 1248), 2940, 1912, 0, 0, 2)])
        let (nudge, input, moves) = opened(canvas: (1920, 1248), points: (1470, 956), scale: 2)
        precondition(moves() == [[800, 500]], "Opening places the pointer where the crosshair is")
        let origin = map.apply(moves()[0])
        for i in 1...200 {
            precondition(nudge.step(.right))
            precondition(map.apply(moves().last!) == origin &+ SIMD2(Int32(i), 0), "Exactly one point each")
        }
        for _ in 0..<200 { nudge.step(.left) }
        precondition(map.apply(moves().last!) == origin && moves().count == 401)
        var acts = 0
        nudge.willAct = { acts += 1 }
        for _ in 0..<20 { nudge.step(.up) }
        precondition(acts == 20, "Every move first stops a page that still glides")
        precondition(map.apply(moves().last!) == origin &- SIMD2(0, 20) && !input.holdsButton)

        // A move from any surface is the next starting point.
        input.mouseMove(x: 3, y: 1246)
        let edge = map.apply([3, 1246])
        precondition(nudge.step(.left) && map.apply(moves().last!) == edge &- SIMD2(1, 0))
        var steps = 0
        nudge.onStep = { steps += 1 }
        for _ in 0..<10 { nudge.step(.left); nudge.step(.down) }
        precondition(map.apply(moves().last!) == [0, 955] && steps < 10, "Clamped, and no feedback at the edge")
        let count = moves().count
        precondition(!nudge.step(.left) && !nudge.step(.down) && moves().count == count)
        input.mouseMove(x: 1919, y: 0)
        for _ in 0..<3 { nudge.step(.right); nudge.step(.up) }
        precondition(map.apply(moves().last!) == [1469, 0])
    }

    /// Two displays in one picture. Steps stay on the display they began on.
    static func testRegions() {
        let displays: [PointStep.Display] = [.init(id: 1, width: 2940, height: 1912, scale: 2),
                                             .init(id: 7, width: 1920, height: 1080, scale: 1)]
        let layout: [PointStep.Region] = [.init(id: 1, x: 1920, y: 0, width: 2940, height: 1912),
                                          .init(id: 7, x: 0, y: 400, width: 1920, height: 1080)]
        let map = EngineMap([((1920, 0, 2940, 1912), 2940, 1912, 0, 0, 2), ((0, 400, 1920, 1080), 1920, 1080, -1920, 0, 1)])
        let steps = PointStep.steps(canvas: .init(id: 0, width: 4860, height: 1912), layout: layout, displays: displays, active: nil)
        precondition(steps.count == 2 && steps.allSatisfy(\.available))
        precondition(PointStep.steps(canvas: .init(id: 0, width: 4860, height: 1912), layout: layout,
                                     displays: [displays[0]], active: nil).isEmpty)
        let input = InputManager(), nudge = PointerNudge(), log = Log()
        input.sendControl = { log.messages.append($0) }
        nudge.configure(steps)
        nudge.open(on: input, center: [1915, 900])
        for i in 1...10 {
            nudge.step(.right)
            precondition(map.apply(log.moves.last!) == [min(-1, -5 + Int32(i)), 500], "Stops at its own right edge")
        }
        input.mouseMove(x: 1924, y: 100)
        for _ in 0..<10 { nudge.step(.left) }
        precondition(map.apply(log.moves.last!) == [0, 50])
    }

    static func testClick() {
        let (nudge, input, _) = opened(canvas: (1920, 1248), points: (1470, 956), scale: 2)
        let log = Log()
        nudge.step(.right)
        let target = input.lastMove!
        var stopped = false
        // Observe one click through the same route.
        let send = input.sendControl!
        input.sendControl = { log.messages.append($0); send($0) }
        input.mouseMove(x: target.x, y: target.y)
        log.messages.removeAll()
        nudge.willAct = { precondition(log.messages.isEmpty, "The glide ends before the click"); stopped = true }
        nudge.click()
        precondition(stopped)
        input.cancelPendingControls()
        precondition(log.text == ["move \(target.x),\(target.y)", "move \(target.x),\(target.y)", "down 0", "up 0"])
        input.mouseButton(0, pressed: true)
        log.messages.removeAll()
        nudge.click()
        precondition(log.messages.isEmpty, "A held item is dropped by its owner, never clicked")
    }

    /// Tapping a trackpad surface clicks where the arrows left the pointer. The
    /// plain way through view points loses pixels to truncation, and with them
    /// whole Mac points.
    static func testTapAfterNudge() {
        let panes = [CGSize(width: 374, height: 442), CGSize(width: 374, height: 177), CGSize(width: 1024, height: 884)]
        var lost = 0
        for (canvas, points, scale) in [((1920, 1248), (1470, 956), 2.0), ((1920, 1080), (1920, 1080), 1.0)] {
            let step = step(canvas, points: points, scale: scale)!
            let map = EngineMap([((0, 0, Int32(canvas.0), Int32(canvas.1)), UInt32(Double(points.0) * scale),
                                  UInt32(Double(points.1) * scale), 0, 0, scale)])
            for pane in panes {
                for (zoom, offset) in [(1.0, CGPoint.zero), (2.7, CGPoint(x: 31.4, y: -17.7))] {
                    let view = TouchViewport(bounds: CGRect(origin: .zero, size: pane), zoomed: zoom, offset, canvas)
                    let later = TouchViewport(bounds: CGRect(origin: .zero, size: pane), zoomed: zoom * 1.3, .zero, canvas)
                    for x in 0..<points.0 {
                        let y = x % points.1
                        let pixel = CGPoint(x: step.x.pixel(for: x), y: step.y.pixel(for: y))
                        var placed = PlacedPixel()
                        let cursor = placed.place(pixel, in: view)
                        let sent = placed.canvasPoint(cursor, in: view)
                        precondition(sent == pixel && map.apply(SIMD2(Int32(sent.x), Int32(sent.y))) == [Int32(x), Int32(y)])
                        // Zooming moves the cursor with the picture.
                        precondition(placed.canvasPoint(later.viewPoint(view.canvasPoint(cursor)), in: later) == pixel)
                        let plain = view.canvasPoint(cursor)
                        if map.apply(SIMD2(Int32(plain.x), Int32(plain.y))) != [Int32(x), Int32(y)] { lost += 1 }
                    }
                }
            }
        }
        precondition(lost > 1000, "The plain way must fail, or this proves nothing: \(lost)")
        let view = TouchViewport(bounds: CGRect(x: 0, y: 0, width: 374, height: 442), zoomed: 1, .zero, (1920, 1248))
        var placed = PlacedPixel()
        var cursor = placed.place(CGPoint(x: 960, y: 624), in: view)
        cursor.x += 0.5
        precondition(placed.canvasPoint(cursor, in: view) == view.canvasPoint(cursor), "A slide ends it")
        print("  \(lost) taps would have missed without the kept pixel")
    }

    /// The Pencil moves the Mac pointer too, so the arrows continue from there.
    static func testPencilPosition() {
        let (nudge, input, moves) = opened(canvas: (1920, 1080), points: (1920, 1080), scale: 1)
        var sent = 0
        input.sendStylus = { _ in sent += 1 }
        func sample(_ x: Float, _ y: Float, phase: UInt8, predicted: Bool = false) {
            input.stylus(StylusSampleData(strokeId: 1, seq: 0, phase: phase, x: x, y: y, pressure: 0.5, tiltX: 0, tiltY: 0,
                                          predicted: predicted, timestampUs: 0))
        }
        sample(300.8, 200.2, phase: 1)
        sample(900, 900, phase: 2, predicted: true)
        precondition(input.lastMove == [301, 200] && sent == 2, "Predictions do not move the Mac pointer")
        precondition(nudge.step(.right) && moves().last! == [302, 200])
    }

    static func testRepeat() async {
        let (nudge, _, moves) = opened(canvas: (1920, 1248), points: (1470, 956), scale: 2)
        var delays = [Duration]()
        nudge.sleep = { delays.append($0); if delays.count == 6 { throw CancellationError() } }
        nudge.press(.right)
        precondition(moves().count == 2, "The first step does not wait")
        for _ in 0..<100 where delays.count < 6 { await Task.yield() }
        precondition(delays == [.milliseconds(400)] + Array(repeating: .milliseconds(100), count: 5))
        precondition(moves().count == 7, "Got \(moves().count)")

        nudge.sleep = { _ in }
        nudge.press(.left)
        nudge.endRepeat()
        let count = moves().count
        for _ in 0..<50 { await Task.yield() }
        precondition(moves().count == count, "A released arrow stops")
    }

    static func testInterruption() {
        let (nudge, input, moves) = opened(canvas: (1920, 1248), points: (1470, 956), scale: 2)
        nudge.press(.right)
        let count = moves().count
        nudge.close()
        precondition(!nudge.isOpen && !nudge.step(.right) && moves().count == count)
        nudge.click()
        precondition(moves().count == count && !input.holdsButton, "Closing never clicks")
        input.mouseMove(x: 960, y: 624)
        input.rescalePointer(from: CGSize(width: 1920, height: 1248), to: CGSize(width: 1280, height: 832))
        precondition(input.lastMove == [640, 416], "The same picture at another size")
        input.rescalePointer(from: CGSize(width: 1280, height: 832), to: .zero)
        precondition(input.lastMove == nil)
        input.mouseMove(x: 960, y: 624)
        input.sendControl = nil
        precondition(input.lastMove == nil, "A new route starts without a position")
        nudge.open(on: input, center: [1, 1])
        precondition(!nudge.isOpen, "Nothing to nudge without a connection")
    }
}

private extension TouchViewport {
    init(bounds: CGRect, zoomed zoom: Double, _ offset: CGPoint, _ canvas: (Int, Int)) {
        self.init(bounds: bounds, canvas: CGSize(width: canvas.0, height: canvas.1), zoom: zoom, offset: offset)
    }
}

@MainActor
private final class Log {
    var messages: [ControlMessage] = []
    var moves: [SIMD2<Int32>] {
        messages.compactMap { if case .mouseMove(let x, let y, true) = $0 { SIMD2(x, y) } else { nil } }
    }
    var text: [String] {
        messages.map {
            switch $0 {
            case .mouseMove(let x, let y, _): "move \(x),\(y)"
            case .mouseButton(let button, let pressed): "\(pressed ? "down" : "up") \(button)"
            default: "other"
            }
        }
    }
}
