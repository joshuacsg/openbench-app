import CoreGraphics
import Foundation

@main
private struct DisplayHintTests {
    /// Reproducible, so a failing sequence can be run again.
    struct Random: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    static let start = ContinuousClock.now
    static func at(_ milliseconds: Int) -> ContinuousClock.Instant { start + .milliseconds(milliseconds) }
    static func scene(_ viewing: UInt32?, _ focused: UInt32?, _ displays: [UInt32] = [1, 2, 3],
                      enabled: Bool = true) -> DisplayHint.Scene {
        .init(viewing: viewing, focused: focused, displays: displays, enabled: enabled)
    }
    static func spot(_ display: UInt32, scale: CGFloat = 3, x: CGFloat = 123.456, y: CGFloat = -78.9) -> ViewerSpot {
        ViewerSpot(display: display, scale: scale, offset: CGPoint(x: x, y: y),
                   canvas: CGSize(width: 2560, height: 1440), bounds: CGSize(width: 390, height: 700))
    }

    static func main() {
        settling()
        refusals()
        roundTrip()
        chained()
        endings()
        labels()
        let hints = random()
        print("Display hint passed settling, refusals, exact return, labels and 200 random sequences (\(hints) hints)")
    }

    static func settling() {
        var hint = DisplayHint()
        hint.update(scene(1, 2), now: at(0))
        precondition(hint.due == at(1200))
        hint.update(scene(1, 2), now: at(1199))
        precondition(hint.suggestion == nil)
        hint.update(scene(1, 2), now: at(1200))
        precondition(hint.suggestion == 2 && hint.due == nil)
        // Switching apps quickly between two displays never settles.
        var busy = DisplayHint()
        for step in 0..<40 {
            busy.update(scene(1, step.isMultiple(of: 2) ? 2 : 3), now: at(step * 1000))
            precondition(busy.suggestion == nil)
        }
        // Focus comes home: the hint goes at once.
        hint.update(scene(1, 1), now: at(1300))
        precondition(hint.suggestion == nil && hint.due == nil)
    }

    static func refusals() {
        for refused in [scene(nil, 2), scene(1, nil), scene(1, 1), scene(1, 2, [1]), scene(1, 2, [2, 3]),
                        scene(1, 9), scene(1, 2, enabled: false), scene(1, 2, [])] {
            var hint = DisplayHint()
            hint.update(refused, now: at(0))
            hint.update(refused, now: at(60_000))
            precondition(hint.suggestion == nil && hint.due == nil)
        }
        // The display goes away between the hint and the tap.
        var hint = settled(viewing: 1, focused: 2)
        hint.update(scene(1, 2, [1, 3]), now: at(2000))
        precondition(hint.suggestion == nil && hint.follow(from: spot(1)) == nil && hint.back == nil)
        // Closed: quiet until focus returns or goes to a third display.
        hint = settled(viewing: 1, focused: 2)
        hint.dismiss()
        for time in stride(from: 2000, to: 90_000, by: 1000) {
            hint.update(scene(1, time % 7000 == 0 ? nil : 2), now: at(time))
            precondition(hint.suggestion == nil)
        }
        hint.update(scene(1, 1), now: at(90_000))
        hint.update(scene(1, 2), now: at(90_600))
        hint.update(scene(1, 2), now: at(91_800))
        precondition(hint.suggestion == 2)
        hint.dismiss()
        hint.update(scene(1, 3), now: at(92_000))
        hint.update(scene(1, 3), now: at(93_200))
        precondition(hint.suggestion == 3)
    }

    static func settled(viewing: UInt32, focused: UInt32) -> DisplayHint {
        var hint = DisplayHint()
        hint.update(scene(viewing, focused), now: at(0))
        hint.update(scene(viewing, focused), now: at(1200))
        precondition(hint.suggestion == focused)
        return hint
    }

    static func roundTrip() {
        for (scale, x, y) in [(CGFloat(1), CGFloat(0), CGFloat(0)), (3, 123.456, -78.9), (6, -900.25, 611.125)] {
            var hint = settled(viewing: 1, focused: 2)
            let before = spot(1, scale: scale, x: x, y: y)
            precondition(hint.follow(from: spot(3)) == nil, "The snapshot must describe what is on screen")
            precondition(hint.follow(from: before) == 2)
            hint.update(scene(2, 2), now: at(1300))
            precondition(hint.suggestion == nil && hint.back == before)
            precondition(hint.goBack() == before && hint.returning == before && hint.back == nil)
            // The dialog is still there. Going back already answered it.
            for time in stride(from: 1400, to: 20_000, by: 600) {
                hint.update(scene(1, 2), now: at(time))
                precondition(hint.suggestion == nil && hint.returning == before)
            }
            hint.arrived()
            precondition(hint.returning == nil && hint.goBack() == nil)
        }
    }

    static func chained() {
        var hint = settled(viewing: 1, focused: 2)
        let origin = spot(1)
        precondition(hint.follow(from: origin) == 2)
        hint.update(scene(2, 3), now: at(2000))
        hint.update(scene(2, 3), now: at(3200))
        precondition(hint.suggestion == 3 && hint.back == origin)
        precondition(hint.follow(from: spot(2)) == 3)
        // Focus on the original display: Back already goes there.
        hint.update(scene(3, 1), now: at(4000))
        hint.update(scene(3, 1), now: at(9000))
        precondition(hint.suggestion == nil && hint.goBack() == origin)
    }

    static func endings() {
        // Choosing a display by hand ends the way back.
        var hint = settled(viewing: 1, focused: 2)
        _ = hint.follow(from: spot(1))
        hint.update(scene(3, 2), now: at(1300))
        precondition(hint.back == nil)
        // So does the end of the stream.
        hint = settled(viewing: 1, focused: 2)
        _ = hint.follow(from: spot(1))
        hint.update(scene(2, nil, []), now: at(1300))
        precondition(hint.back == nil && hint.goBack() == nil)
        // The first display is gone: report it, and stay.
        hint = settled(viewing: 1, focused: 2)
        _ = hint.follow(from: spot(1))
        hint.update(scene(2, 2, [2, 3]), now: at(1300))
        precondition(hint.back != nil && hint.goBack() == nil && hint.back == nil && hint.returning == nil)
        // Another display is chosen before the first picture arrives.
        hint = settled(viewing: 1, focused: 2)
        _ = hint.follow(from: spot(1))
        _ = hint.goBack()
        hint.update(scene(3, 2), now: at(1300))
        precondition(hint.returning == nil)
    }

    static func labels() {
        let list: [(id: UInt32, name: String, width: Int, height: Int)] = [
            (5, "Studio Display", 2560, 1440), (9, "", 1920, 1080), (7, "DELL", 1920, 1080), (8, "DELL", 3840, 2160)
        ]
        precondition(DisplayHint.label(for: 5, in: list) == "Studio Display")
        precondition(DisplayHint.label(for: 9, in: list) == "Display 2")
        precondition(DisplayHint.label(for: 7, in: list) == "DELL · 1920 × 1080")
        precondition(DisplayHint.label(for: 8, in: list) == "DELL · 3840 × 2160")
        precondition(DisplayHint.label(for: 1, in: list) == nil)
    }

    static func random() -> Int {
        var hints = 0
        for seed in 0..<200 {
            var random = Random(state: UInt64(seed))
            var hint = DisplayHint()
            var viewing: UInt32 = 1, focused: UInt32? = 1
            var clock = 0, focusSince = 0
            var closed: UInt32?
            for _ in 0..<400 {
                clock += Int.random(in: 50...700, using: &random)
                if Int.random(in: 0..<6, using: &random) == 0 {
                    let next = [UInt32(1), 2, 3, nil].randomElement(using: &random)!
                    if next != focused { focused = next; focusSince = clock }
                }
                if focused == viewing || focused != nil && focused != closed { closed = nil }
                hint.update(scene(viewing, focused), now: at(clock))
                guard let suggestion = hint.suggestion else { continue }
                hints += 1
                precondition(suggestion == focused && suggestion != viewing, "seed \(seed): names the viewed display")
                precondition(clock - focusSince >= 1200, "seed \(seed): too early")
                precondition(suggestion != closed, "seed \(seed): repeated after closing")
                switch Int.random(in: 0..<4, using: &random) {
                case 0:
                    hint.dismiss()
                    closed = suggestion
                case 1:
                    let before = spot(viewing, scale: .random(in: 1...6, using: &random),
                                      x: .random(in: -900...900, using: &random))
                    let origin = hint.back ?? before
                    precondition(hint.follow(from: before) == suggestion)
                    viewing = suggestion
                    hint.update(scene(viewing, focused), now: at(clock))
                    if Bool.random(using: &random) {
                        precondition(hint.goBack() == origin, "seed \(seed): Back lost the view")
                        viewing = origin.display
                        closed = focused == viewing ? nil : focused
                        focusSince = clock
                        hint.update(scene(viewing, focused), now: at(clock))
                        precondition(hint.returning == origin)
                        hint.arrived()
                    }
                default: break
                }
            }
        }
        precondition(hints > 500)
        return hints
    }
}
