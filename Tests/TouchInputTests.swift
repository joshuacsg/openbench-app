// Standalone macOS checks, no app or simulator required.
// d=$(mktemp -d) && swiftc -swift-version 6 -parse-as-library Shared/InputManager.swift iOS/TouchInputManager.swift Tests/TouchInputTests.swift -o "$d/touch" && "$d/touch"
import Foundation
import CoreGraphics

@main
@MainActor
private enum TouchInputTests {
    static func main() {
        testDrag()
        testInterruption()
        testButtonRelease()
        testReleaseRetries()
        testRouteChange()
        testMouseGain()
        testMapping()
        testLetterbox()
        print("Touch input checks passed")
    }

    static func testDrag() {
        var drag = TouchDragState()
        drag.begin(at: .zero, time: 0)
        precondition(drag.move(to: CGPoint(x: 3, y: 4)) == nil)
        precondition(drag.hold() && drag.dragging && drag.locked)
        precondition(!drag.hold())
        precondition(drag.end(at: 0.6) == .none && drag.locked)
        // Multiple lifts and new origins must neither click nor release.
        for time in [1.0, 2, 3] {
            drag.begin(at: CGPoint(x: 50, y: 60), time: time)
            precondition(!drag.hold())
            precondition(drag.move(to: CGPoint(x: 45, y: 60)) == nil)
            precondition(drag.move(to: CGPoint(x: 44, y: 60)) == CGPoint(x: -6, y: 0))
            precondition(drag.move(to: CGPoint(x: 42, y: 61)) == CGPoint(x: -2, y: 1))
            precondition(drag.end(at: time + 0.1) == .none && drag.dragging)
        }
        drag.begin(at: .zero, time: 4)
        precondition(drag.end(at: 4.1) == .release && !drag.dragging)
        drag.begin(at: .zero, time: 4.2)
        _ = drag.move(to: CGPoint(x: 20, y: 0))
        precondition(!drag.hold() && !drag.dragging, "Drop must not arm another drag")
        precondition(drag.end(at: 4.3) == .none)

        drag.begin(at: .zero, time: 5)
        precondition(drag.end(at: 5.1) == .click)
        drag.begin(at: .zero, time: 5.2)
        precondition(drag.end(at: 5.3) == .click, "Double tap")
        drag.begin(at: .zero, time: 5.4)
        _ = drag.move(to: CGPoint(x: 6, y: 0))
        precondition(drag.dragging && !drag.locked && !drag.hold())
        precondition(drag.end(at: 6) == .release && !drag.dragging, "Tap-and-a-half")
        drag.begin(at: .zero, time: 7)
        precondition(drag.end(at: 7.1) == .click)
        drag.begin(at: .zero, time: 7.5)
        _ = drag.move(to: CGPoint(x: 6, y: 0))
        precondition(!drag.dragging && drag.end(at: 8) == .none, "Expired tap")
    }

    static func testInterruption() {
        var drag = TouchDragState()
        drag.begin(at: .zero, time: 0)
        drag.cancel()
        precondition(!drag.hold() && drag.end(at: 1) == .none)
        drag.begin(at: .zero, time: 2)
        precondition(drag.hold())
        _ = drag.move(to: CGPoint(x: 10, y: 0))
        precondition(drag.end(at: 3) == .none)
        drag.cancel()
        drag.cancel()
        precondition(!drag.locked && !drag.dragging)
        precondition(drag.move(to: .zero) == nil && drag.end(at: 4) == .none)
        drag.begin(at: .zero, time: 5)
        precondition(drag.end(at: 5.1) == .click)
        drag.begin(at: .zero, time: 5.2)
        _ = drag.move(to: CGPoint(x: 10, y: 0))
        drag.cancel()
        precondition(!drag.dragging && drag.end(at: 6) == .none)
    }

    static func testButtonRelease() {
        let manager = InputManager()
        let button = TouchButtonState()
        var events = [String]()
        manager.sendControl = {
            if case let .mouseButton(index, pressed) = $0 {
                events.append("\(index) " + (pressed ? "down" : "up"))
            }
        }
        button.press(0, on: manager)
        button.press(1, on: manager)
        button.release()
        button.release()
        precondition(events == ["0 down", "0 up", "1 down", "1 up"])
        events.removeAll()
        button.press(0, on: manager)
        manager.sendControl = nil
        button.release()
        button.release()
        precondition(events == ["0 down", "0 up"], "Teardown must release via the original route")
    }

    static func testReleaseRetries() {
        let manager = InputManager()
        var releases = [String]()
        manager.sendControl = { message in
            MainActor.preconditionIsolated()
            switch message {
            case .keyEvent(let key, let modifiers, false):
                releases.append("\(key)/\(modifiers)")
            case .mouseButton(let button, false):
                releases.append("button\(button)")
            default: break
            }
        }
        func waitForRetries() {
            // Both redundant releases (50 and 150 ms) must have had time to run.
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        }

        manager.keyUp("a", modifiers: 8)
        manager.mouseButton(0, pressed: false)
        manager.keyDown("a")
        manager.mouseButton(0, pressed: true)
        manager.keyUp("b", modifiers: 2)
        manager.mouseButton(1, pressed: false)
        waitForRetries()
        precondition(releases.filter { $0 == "a/8" }.count == 1, "A re-pressed key stays down")
        precondition(releases.filter { $0 == "button0" }.count == 1, "A new drag stays held")
        precondition(releases.filter { $0 == "b/2" }.count == 3)
        precondition(releases.filter { $0 == "button1" }.count == 3)

        releases.removeAll()
        manager.keyUp("a")
        manager.mouseButton(0, pressed: false)
        manager.keyDown("a")
        manager.mouseButton(0, pressed: true)
        manager.keyUp("a")
        manager.mouseButton(0, pressed: false)
        waitForRetries()
        precondition(releases.filter { $0 == "a/0" }.count == 4, "Only the newest key release retries")
        precondition(releases.filter { $0 == "button0" }.count == 4, "Only the newest drag release retries")

        releases.removeAll()
        manager.keyUp("a")
        manager.mouseButton(0, pressed: false)
        manager.cancelPendingControls()
        waitForRetries()
        precondition(releases == ["a/0", "button0"], "Explicit cancellation stops all retries")
    }

    static func testRouteChange() {
        let manager = InputManager()
        let button = TouchButtonState()
        var original = [ControlMessage]()
        var replacement = [ControlMessage]()
        manager.sendControl = { original.append($0) }
        let route = TouchInputRoute(manager)!
        manager.keyDown("c", modifiers: 8)
        manager.keyUp("a")
        manager.mouseButton(1, pressed: false)
        button.press(0, on: manager)
        manager.sendControl = { replacement.append($0) }
        manager.mouseButton(0, pressed: true)
        route.releaseKey("c", modifiers: 8)
        button.release()
        button.release()
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        guard original.count == 6, case .keyEvent("c", 8, false) = original[4],
              case .mouseButton(0, false) = original.last,
              replacement.count == 1, case .mouseButton(0, true) = replacement.first else {
            preconditionFailure("Teardown releases the original key and drag once and leaves the new route untouched")
        }
    }

    static func testMouseGain() {
        let bounds = CGRect(x: 0, y: 0, width: 500, height: 300)
        let view = TouchViewport(bounds: bounds, canvas: bounds.size, zoom: 1, offset: .zero)
        let center = CGPoint(x: 250, y: 150)
        let next = CGPoint(x: 270, y: 130)
        for gain in [CGFloat(0.25), 0.5, 1, 2, 4] {
            let point = view.mouseTarget(from: center, previous: center, current: next, speed: gain)
            check(point, CGPoint(x: 250 + gain * 20, y: 150 - gain * 20))
            check(view.mouseTarget(from: point, previous: next, current: next, speed: gain), point)
            let corner = view.mouseTarget(from: point, previous: next, current: CGPoint(x: 500, y: 0), speed: gain)
            check(view.resolve(corner, follow: false).point, CGPoint(x: 500, y: 0))
        }
    }

    static func testMapping() {
        let canvas = CGSize(width: 1920, height: 1080)
        for size in [CGSize(width: 390, height: 844), CGSize(width: 1024, height: 768),
                     CGSize(width: 1200, height: 400)] {
            let bounds = CGRect(origin: .zero, size: size)
            for zoom in [CGFloat(1), 1.2, 2, 6] {
                var view = TouchViewport(bounds: bounds, canvas: canvas, zoom: zoom, offset: .zero)
                for point in [CGPoint.zero, CGPoint(x: 147.5, y: 922), CGPoint(x: 1920, y: 1080)] {
                    check(view.canvasPoint(view.viewPoint(point)), point)
                }
                let outside = CGPoint(x: -10, y: -20)
                check(view.canvasPoint(view.viewPoint(outside)), outside) // link crossing
                for x in [CGFloat(1), -1] {
                    for y in [CGFloat(1), -1] {
                        let target = CGPoint(x: size.width * 10 * x, y: size.height * 10 * y)
                        check(view.resolve(target, follow: false).offset, view.offset)
                        let moved = view.resolve(target, follow: true)
                        check(moved.offset, view.clampedOffset(moved.offset))
                        view = TouchViewport(bounds: bounds, canvas: canvas, zoom: zoom, offset: moved.offset)
                        check(view.canvasPoint(moved.point), CGPoint(x: x > 0 ? canvas.width : 0,
                                                                    y: y > 0 ? canvas.height : 0))
                    }
                }
                // Cross the whole canvas with sub-pixel steps. Every pan
                // must preserve the same requested canvas-space displacement.
                var point = view.viewPoint(.zero)
                for _ in 0..<400 {
                    let target = CGPoint(x: point.x + 8.75, y: point.y + 3.125)
                    let expected = view.canvasPoint(target)
                    let result = view.resolve(target, follow: true)
                    view = TouchViewport(bounds: bounds, canvas: canvas, zoom: zoom, offset: result.offset)
                    point = result.point
                    check(view.canvasPoint(point), CGPoint(x: min(canvas.width, expected.x),
                                                           y: min(canvas.height, expected.y)))
                }
            }
        }
    }

    /// The Mac keeps its shape while the phone turns or opens its keyboard, so
    /// the picture gets bars. A tap must still land where it looks.
    static func testLetterbox() {
        let portrait = CGRect(x: 0, y: 0, width: 390, height: 700)
        let landscape = CGRect(x: 0, y: 0, width: 844, height: 285)
        let typing = CGRect(x: 0, y: 0, width: 390, height: 410)
        for canvas in [CGSize(width: 1424, height: 2560), CGSize(width: 2560, height: 960), CGSize(width: 2560, height: 1600)] {
            for bounds in [portrait, landscape, typing] {
                let view = TouchViewport(bounds: bounds, canvas: canvas, zoom: 1, offset: .zero)
                let scale = min(bounds.width / canvas.width, bounds.height / canvas.height)
                let picture = CGSize(width: canvas.width * scale, height: canvas.height * scale)
                let left = (bounds.width - picture.width) / 2, top = (bounds.height - picture.height) / 2
                precondition(left > -0.001 && top > -0.001, "The whole desktop stays visible")
                for (x, y) in [(CGFloat(0), CGFloat(0)), (1, 0), (0, 1), (1, 1), (0.5, 0.5)] {
                    let tap = CGPoint(x: left + picture.width * x, y: top + picture.height * y)
                    let hit = view.canvasPoint(tap)
                    precondition(abs(hit.x - canvas.width * x) < 1 && abs(hit.y - canvas.height * y) < 1,
                                 "\(canvas) in \(bounds): \(hit)")
                }
            }
        }
    }

    static func check(_ actual: CGPoint, _ expected: CGPoint) {
        precondition(hypot(actual.x - expected.x, actual.y - expected.y) < 0.00001,
                     "Got \(actual), expected \(expected)")
    }
}
