// The UIKit wiring of the same types is covered by Scripts/test-input-surface.sh.
import CoreGraphics
import Foundation

@main
@MainActor
private enum ThumbControlTests {
    static func main() {
        testArmedClicks()
        testArmingEndsTapAndAHalf()
        testAimContact()
        testStrip()
        testWholeUnits()
        testGeometry()
        testPadPlacement()
        print("Thumb control checks passed")
    }

    /// 1,000 random contacts through the types the trackpad surface uses.
    static func testArmedClicks() {
        var random = SeededGenerator(state: 12)
        let manager = InputManager(), button = TouchButtonState(), arm = SecondaryClickArm()
        var down = [UInt8](), up = [UInt8]()
        manager.sendControl = {
            if case .mouseButton(let index, let pressed) = $0 { pressed ? down.append(index) : up.append(index) }
        }
        var drag = TouchDragState()
        var time = 0.0, secondaries = 0, primaries = 0
        for _ in 0..<1000 {
            time += 1
            switch Int.random(in: 0..<4, using: &random) {
            case 0: arm.arm()
            case 1:
                let wasArmed = arm.armed
                precondition(arm.cancel() == wasArmed && !arm.armed && !arm.cancel())
            case 2: // A slip moves the pointer, clicks nothing and keeps the arm.
                let before = arm.armed
                drag.begin(at: .zero, time: time, aiming: arm.armed)
                precondition(drag.move(to: CGPoint(x: 30, y: 0)) != nil && !drag.dragging)
                precondition(drag.end(at: time + 0.1) == .none && arm.armed == before)
            default:
                let expected: UInt8 = arm.armed ? 1 : 0
                drag.begin(at: .zero, time: time, aiming: arm.armed)
                precondition(drag.end(at: time + 0.1) == .click)
                down.removeAll(); up.removeAll()
                let index = arm.buttonForTap()
                button.press(index, on: manager)
                button.release()
                precondition(down == [expected] && up == [expected] && !arm.armed)
                if index == 1 { secondaries += 1 } else { primaries += 1 }
            }
            manager.cancelPendingControls()
        }
        precondition(secondaries > 50 && primaries > 50, "The sequence must cover both buttons")
    }

    /// A tap just before arming must not turn the aiming slide into a drag.
    static func testArmingEndsTapAndAHalf() {
        var drag = TouchDragState()
        drag.begin(at: .zero, time: 0)
        precondition(drag.end(at: 0.05) == .click)
        drag.begin(at: .zero, time: 0.1, aiming: true)
        _ = drag.move(to: CGPoint(x: 40, y: 0))
        precondition(!drag.dragging && drag.end(at: 0.3) == .none)
    }

    static func testAimContact() {
        var aim = AimContact()
        precondition(!aim.move(to: .zero) && !aim.end(at: .zero), "Nothing before a contact begins")
        aim.begin(at: .zero)
        precondition(aim.active && !aim.move(to: CGPoint(x: 7.9, y: 0)))
        precondition(aim.end(at: CGPoint(x: 0, y: 7.9)) && !aim.active)
        aim.begin(at: .zero)
        precondition(aim.move(to: CGPoint(x: 8, y: 0)))
        precondition(aim.move(to: .zero), "Coming back does not turn a slip into a tap")
        precondition(!aim.end(at: .zero))
        aim.begin(at: .zero)
        precondition(!aim.end(at: CGPoint(x: 20, y: 0)), "The last displacement can arrive with the lift")
        aim.begin(at: .zero)
        aim.cancel()
        precondition(!aim.active && !aim.end(at: .zero))
    }

    static func testStrip() {
        var strip = ThumbScroll()
        strip.begin(at: 100, time: 0)
        precondition(strip.move(to: 107.9, time: 0.01) == nil && strip.move(to: 92.1, time: 0.02) == nil)
        precondition(strip.end(at: 0.03) == 0 && !strip.scrolling, "A touch below the slop does nothing")
        strip.begin(at: 100, time: 1)
        let first = strip.move(to: 88, time: 1.01)!
        precondition(first.first && first.dy == -12, "The first step includes the slop")
        let second = strip.move(to: 80, time: 1.02)!
        precondition(!second.first && second.dy == -8)
        precondition(abs(strip.end(at: 1.02) - -1000) < 0.001, "Up is negative, like a finger on the page")
        strip.begin(at: 100, time: 2)
        _ = strip.move(to: 60, time: 2.02)
        precondition(strip.end(at: 2.2) == 0, "A pause before the lift does not glide")
        strip.begin(at: 100, time: 3)
        _ = strip.move(to: 60, time: 3.02)
        strip.cancel()
        precondition(strip.move(to: 0, time: 3.03) == nil && strip.end(at: 3.04) == 0)
    }

    static func testWholeUnits() {
        for step in [0.3, -0.3, 0.15, 7.25] {
            var units = WholeUnits(), sum = 0.0
            for _ in 0..<100 {
                let whole = units.take(step)
                precondition(whole == whole.rounded() && Double(Int32(whole)) == whole)
                sum += whole
            }
            precondition(abs(sum - step * 100) < 1, "Got \(sum) for 100 steps of \(step)")
        }
    }

    static func testGeometry() {
        // The panes of InputDeckTests, then full-screen iPhone and iPad panes.
        let panes = [CGSize(width: 302, height: 385), CGSize(width: 393, height: 681), CGSize(width: 744, height: 250),
                     CGSize(width: 1024, height: 884), CGSize(width: 730, height: 70), CGSize(width: 304, height: 100),
                     CGSize(width: 390, height: 700), CGSize(width: 844, height: 330), CGSize(width: 80, height: 700)]
        for pane in panes {
            for edge in [ThumbEdge.left, .right] {
                guard let controls = ThumbControlGeometry(pane: pane, edge: edge) else {
                    precondition(pane.height < 168 || pane.width < 92, "Hidden at \(pane)")
                    continue
                }
                let bounds = CGRect(origin: .zero, size: pane)
                for rect in [controls.strip, controls.button] {
                    precondition(bounds.contains(rect) && rect.width == 44)
                    precondition(edge == .left ? rect.minX >= 24 : pane.width - rect.maxX >= 24)
                }
                precondition((100...220).contains(controls.strip.height) && controls.button.height == 44)
                precondition(!controls.strip.intersects(controls.button) && controls.strip.maxY < controls.button.minY)
                if pane.height >= 256 { // Clear of the corner controls.
                    precondition(controls.strip.minY >= 52 && pane.height - controls.button.maxY >= 52)
                }
            }
            precondition(ThumbControlGeometry(pane: pane, edge: .off) == nil)
        }
        precondition(ThumbControlGeometry(pane: panes[4], edge: .left) == nil)
        precondition(ThumbControlGeometry(pane: panes[5], edge: .right) == nil)
    }

    static func testPadPlacement() {
        let pane = CGSize(width: 390, height: 700), pad = CGSize(width: 164, height: 216)
        func left(_ pointer: CGPoint?, current: Bool) -> Bool {
            NudgePadPlacement.onLeft(pane: pane, pad: pad, inset: (12, 80), bottom: 12, pointer: pointer,
                                     preferred: false, current: current)
        }
        precondition(!left(nil, current: false))
        precondition(!left(CGPoint(x: 100, y: 100), current: false))
        precondition(left(CGPoint(x: 250, y: 600), current: false), "The pointer is under the right pad")
        precondition(left(CGPoint(x: 250, y: 600), current: true))
        precondition(!left(CGPoint(x: 60, y: 600), current: true), "The pointer is under the left pad")
        precondition(left(CGPoint(x: 250, y: 100), current: true), "Stay put when nothing is covered")
    }
}

private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
