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
        testPadLayout()
        testMinimapCorner()
        testNudgeCorner()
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
                let index = arm.buttonForTap
                button.press(index, on: manager, spending: arm)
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

    private static func insets(_ pane: CGSize, _ edge: ThumbEdge) -> (left: CGFloat, right: CGFloat) {
        guard ThumbControlGeometry(pane: pane, edge: edge) != nil else { return (12, 12) }
        return edge == .left ? (80, 12) : (12, 80)
    }

    /// Where the overlay puts the pad on its own side.
    private static func pad(_ layout: NudgePadLayout, _ pane: CGSize, _ edge: ThumbEdge) -> CGRect {
        let inset = insets(pane, edge)
        return CGRect(x: edge == .left ? inset.left : pane.width - inset.right - layout.width,
                      y: pane.height - NudgePadLayout.bottom - layout.height, width: layout.width, height: layout.height)
    }

    /// Four 44 pt arrows stay in the picture and beside the strip in every
    /// pane the keys and the separate pad leave.
    static func testPadLayout() {
        var seen = [NudgePadLayout]()
        for width in stride(from: CGFloat(304), through: 1366, by: 10) {
            for height in stride(from: CGFloat(200), through: 1000, by: 25) {
                for padHeight: CGFloat? in [nil, 186, 500] {
                    for keysHeight: CGFloat? in [nil, 244] {
                        let pane = InputDeckGeometry(size: CGSize(width: width, height: height),
                                                     padHeight: padHeight, keysHeight: keysHeight).video
                        for edge in [ThumbEdge.off, .left, .right] {
                            guard let layout = NudgePadLayout.fitting(pane: pane, insets: insets(pane, edge)) else {
                                precondition(pane.height < 124 && pane.width < 364, "Not offered at \(pane)")
                                continue
                            }
                            if !seen.contains(layout) { seen.append(layout) }
                            let frame = pad(layout, pane, edge)
                            precondition(CGRect(origin: .zero, size: pane).contains(frame), "\(layout) at \(pane)")
                            if let strip = ThumbControlGeometry(pane: pane, edge: edge) {
                                precondition(!frame.intersects(strip.strip) && !frame.intersects(strip.button))
                            }
                        }
                    }
                }
            }
        }
        precondition(seen.count == 3)
        // A 390 pt phone with the Mac keys and the separate pad open.
        let phone = CGSize(width: 374, height: 177)
        precondition(NudgePadLayout.row.width > phone.width - 92, "One row does not fit beside the strip")
        precondition(NudgePadLayout.fitting(pane: phone, insets: insets(phone, .right)) == .twoRows)
        precondition(NudgePadLayout.fitting(pane: phone, insets: (12, 12)) == .row)
        precondition(NudgePadLayout.fitting(pane: CGSize(width: 300, height: 100), insets: (12, 12)) == nil)
    }

    /// The minimap opens lower right, where the strip and the pad also are.
    static func testMinimapCorner() {
        let canvas = CGSize(width: 1920, height: 1248)
        func panel(_ pane: CGSize, _ taken: [CGRect], left: Bool = false, top: Bool = false) -> CGRect {
            let layout = MinimapLayout.fitting(bounds: pane, canvas: canvas, avoiding: taken)
            let corner = layout.corner(left: left, top: top, avoiding: taken)
            let middle = layout.center(left: corner.left, top: corner.top)
            return CGRect(x: middle.x - layout.panel.width / 2, y: middle.y - layout.panel.height / 2,
                          width: layout.panel.width, height: layout.panel.height)
        }
        let phone = CGSize(width: 374, height: 442)
        let usual = panel(phone, [])
        precondition(usual.midX > 187 && usual.midY > 221, "Lower right when nothing is in the way")
        precondition(panel(phone, [], left: true, top: true).midX < 187)
        precondition(MinimapLayout.fitting(bounds: phone, canvas: canvas, avoiding: []).compact == false)
        // The SE leaves 359 x 171 with both decks open. Start at the shortest
        // pane that can still fit the strip, and exercise both handednesses.
        let phones = [304, 320, 343, 359, 374, 390, 414, 430].flatMap { width in
            stride(from: 168, through: 700, by: 3).map { CGSize(width: width, height: $0) }
        }
        for pane in phones + [phone, CGSize(width: 374, height: 177), CGSize(width: 393, height: 681), CGSize(width: 744, height: 250),
                     CGSize(width: 1024, height: 884)] {
            for edge in [ThumbEdge.left, .right] {
                let strip = ThumbControlGeometry(pane: pane, edge: edge)!
                let side: CGFloat = pane.height < NudgePadLayout.short ? 80 : 24
                let button = CGRect(x: edge == .left ? side : pane.width - side - 110, y: pane.height - 52, width: 110, height: 44)
                let layout = NudgePadLayout.fitting(pane: pane, insets: insets(pane, edge))!
                for nudge in [button, pad(layout, pane, edge)] {
                    let taken = [strip.strip, strip.button, nudge]
                    for (left, top) in [(false, false), (true, false), (false, true), (true, true)] {
                        let map = panel(pane, taken, left: left, top: top)
                        precondition(CGRect(origin: .zero, size: pane).contains(map))
                        precondition(map.height >= 44 && map.width >= 196, "Minimap buttons squeezed in \(pane)")
                        precondition(!taken.contains { $0.intersects(map) }, "\(map) covers \(taken) in \(pane)")
                    }
                }
            }
        }
        let strip = ThumbControlGeometry(pane: phone, edge: .right)!
        precondition(usual.intersects(strip.strip), "The usual corner would be covered")
    }

    /// Fit is lower left and Resize Mac to fit lower right. Neither hides under
    /// Nudge or its open pad, and neither pushes them onto the strip.
    static func testNudgeCorner() {
        for width in [CGFloat(320), 374, 414, 651, 1024] {
            for height in stride(from: CGFloat(177), through: 900, by: 1) {
                let pane = CGSize(width: width, height: height)
                for edge in [ThumbEdge.off, .left, .right] {
                    let left = edge == .left
                    // Resize Mac to fit is the wider of the two.
                    let corner = CGRect(x: left ? 8 : width - 8 - 190, y: height - 52, width: 190, height: 44)
                    let strip = ThumbControlGeometry(pane: pane, edge: edge)
                    let side: CGFloat = NudgeCorner.besideStrip(pane: pane, taken: true) && strip != nil ? 80 : 24
                    let button = CGRect(x: left ? side : width - side - 110,
                                        y: height - 44 - NudgeCorner.bottom(pane: pane, height: 44, taken: true), width: 110, height: 44)
                    precondition(!button.intersects(corner), "Nudge covers the corner button in \(pane), \(edge)")
                    precondition(CGRect(origin: .zero, size: pane).contains(button))
                    guard let layout = NudgePadLayout.fitting(pane: pane, insets: insets(pane, edge)) else { continue }
                    let raised = NudgeCorner.bottom(pane: pane, height: layout.height, taken: true)
                    var open = pad(layout, pane, edge)
                    open.origin.y = height - raised - layout.height
                    precondition(CGRect(origin: .zero, size: pane).contains(open))
                    if height >= layout.height + 60 { precondition(!open.intersects(corner), "The pad covers it in \(pane)") }
                    guard let strip else { continue }
                    for control in [strip.strip, strip.button] {
                        precondition(!control.intersects(button) && !control.intersects(open), "On the strip in \(pane), \(edge)")
                    }
                }
            }
        }
        precondition(NudgeCorner.bottom(pane: CGSize(width: 374, height: 442), height: 44, taken: false) == NudgePadLayout.bottom)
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
