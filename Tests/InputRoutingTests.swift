// The real UIKit input views as a Mac Catalyst process, without an app, a
// screen or a simulator. Scripts/test-input-surface.sh covers them on screen.
import SwiftUI
import UIKit

/// Stand-ins for names outside the files under test. None of them is reached.
extension CompanionKey { static func viewerAccount(address: String) -> String { address } }
final class StreamCursorState: ObservableObject { @Published var position: CGPoint? }
struct StreamSettingsView: View {
    let onApply: (UInt32, UInt32, UInt32) -> Void
    var body: some View { EmptyView() }
}

@main
@MainActor
private enum InputRoutingTests {
    static let assist = InputAssist()
    static let input = InputManager()
    static let picture = InputCaptureView(frame: CGRect(x: 0, y: 0, width: 374, height: 442))
    static let pad = InputCaptureView(frame: CGRect(x: 0, y: 0, width: 374, height: 186))
    static var log = [String]()

    static func main() {
        input.sendControl = { message in
            switch message {
            case .mouseMove(let x, let y, _): log.append("move \(x),\(y)")
            case .mouseButton(let button, let down): log.append("\(down ? "down" : "up") \(button)")
            case .trackpadScroll(_, _, let phase, _, _): if phase != .changed { log.append("\(phase)") }
            default: break
            }
        }
        input.sendStylus = { log.append("pen \($0.phase)") }
        pad.constrainTrackpadToCanvas = true
        for view in [picture, pad] {
            view.isInFront = { true }
            view.inputManager = input
            view.canvasSize = CGSize(width: 1920, height: 1248)
            view.trackpadGestures = true
            view.adopt(OneHandPreferences(), assist: assist)
        }
        pad.trackpadMode = true
        precondition(assist.picture === picture)
        assist.nudge.configure(PointStep.steps(canvas: .init(id: 0, width: 1920, height: 1248), layout: [],
                                               displays: [.init(id: 1, width: 2940, height: 1912, scale: 2)], active: 1))
        assist.nudge.onMove = { pixel in
            for view in [picture, pad] { view.adoptCursor(canvas: CGPoint(x: Int(pixel.x), y: Int(pixel.y))) }
        }
        taps()
        glides()
        pencil()
        overlay()
        linkedDisplay()
        refusedRightClick()
        print("Input routing checks passed")
    }

    private static func reset() {
        input.cancelPendingControls()
        log.removeAll()
    }

    private static func tap(_ view: InputCaptureView, at point: CGPoint = CGPoint(x: 120, y: 100), pencil: Bool = false) {
        let touch = FakeTouch(point, pencil: pencil)
        view.touchesBegan([touch], with: nil)
        touch.lift()
        view.touchesEnded([touch], with: nil)
    }

    private static func expect(_ wanted: [String], _ name: String, line: UInt = #line) {
        precondition(log == wanted, "\(name): \(log), not \(wanted)", line: line)
    }

    /// An idle picture may need a new frame. Its first tap must not silently
    /// turn the next one into a primary click, or reappear on its own.
    private static func refusedRightClick() {
        let old = input.sendControl
        defer { input.cancelPendingControls(); input.sendControl = old }
        for (view, trackpad, pencil) in [(picture, false, false), (picture, false, true), (pad, true, false)] {
            reset()
            view.trackpadMode = trackpad
            view.cancelInput()
            var accepted = [UInt8](), attempts = [UInt8]()
            var fresh = false
            input.route { message in
                if case .mouseButton(let button, true) = message {
                    attempts.append(button)
                    if fresh { accepted.append(button) }
                }
                return fresh
            }
            assist.secondary.arm()
            tap(view, pencil: pencil)
            input.cancelPendingControls()
            precondition(attempts == [1] && accepted.isEmpty && assist.secondary.armed,
                         "a refused tap spent the right-click")
            fresh = true
            tap(view, pencil: pencil)
            input.cancelPendingControls()
            precondition(attempts == [1, 1] && accepted == [1] && !assist.secondary.armed,
                         "the next tap was not exactly one right-click")
        }
    }

    /// A tap on either trackpad surface presses the pixel the arrows left.
    private static func taps() {
        picture.trackpadMode = true
        assist.nudge.open(on: input, center: [960, 624])
        for view in [picture, pad] {
            for step in 0..<400 {
                assist.nudge.step(step.isMultiple(of: 3) ? .down : .right)
                let aimed = input.lastMove!
                reset()
                tap(view)
                input.cancelPendingControls()
                expect(["move \(aimed.x),\(aimed.y)", "down 0", "up 0"], "tap after a nudge")
                view.touchesCancelled([], with: nil) // No tap-and-a-half.
            }
            assist.nudge.close()
            assist.nudge.open(on: input, center: [960, 624])
            input.mouseMove(x: 300, y: 200)
        }
        assist.nudge.close()
        picture.trackpadMode = false
        reset()
    }

    private static func flick() {
        reset()
        picture.thumbScroll(-30, phase: .began)
        picture.thumbScroll(-40, phase: .changed)
        picture.thumbScroll(0, phase: .ended, velocity: -3600)
        expect(["began"], "the strip glides")
    }

    private static func glides() {
        flick()
        tap(pad)
        precondition(log.prefix(2) == ["began", "cancelled"] && log.contains("down 0"), "A tap on the pad stops the glide: \(log)")
        pad.touchesCancelled([], with: nil)

        flick()
        twoFingerScroll()
        expect(["began", "cancelled", "began"], "a scroll on the pad has the stream to itself")
        pad.cancelInput()

        // The thumb still drags the strip.
        reset()
        picture.thumbScroll(-30, phase: .began)
        twoFingerScroll()
        picture.thumbScroll(0, phase: .ended, velocity: -3600)
        expect(["began", "cancelled", "began"], "the strip hands the stream over")
        pad.cancelInput()

        assist.nudge.open(on: input, center: [960, 624])
        for act in [{ assist.nudge.click() }, { _ = assist.nudge.step(.left) }] {
            flick()
            act()
            precondition(log.prefix(2) == ["began", "cancelled"] && log.count > 2, "The nudge pad stops the glide: \(log)")
        }
        assist.nudge.close()

        flick()
        picture.cancelInput()
        expect(["began", "cancelled"], "cancelInput() ends the glide")
    }

    private static func twoFingerScroll() {
        let fingers = [FakeTouch(CGPoint(x: 100, y: 40)), FakeTouch(CGPoint(x: 160, y: 40))]
        pad.touchesBegan(Set(fingers), with: FakeEvent(Set(fingers)))
        for step in 1...4 {
            fingers.forEach { $0.move(by: 14, after: 0.02 * Double(step)) }
            pad.touchesMoved(Set(fingers), with: FakeEvent(Set(fingers)))
        }
    }

    /// The real overlay measures itself. The pad stays in the picture and off
    /// the strip, also in what a phone keeps above the Mac keys and the pad.
    private static func overlay() {
        for size in [CGSize(width: 374, height: 177), CGSize(width: 374, height: 442), CGSize(width: 744, height: 250)] {
            for edge in [ThumbEdge.left, .right] {
                var preferences = OneHandPreferences()
                (preferences.thumbEdge, preferences.nudge) = (edge, true)
                let renderer = ImageRenderer(content: OneHandOverlay(
                    preferences: preferences, directTouch: true, size: size, canvas: picture.canvasSize, zoomed: false,
                    input: input, assist: assist, cursor: StreamCursorState(), applySettings: { _, _, _ in },
                    center: { [960, 624] }))
                for open in [false, true] {
                    if open { assist.nudge.open(on: input, center: [960, 624]) }
                    _ = renderer.uiImage
                    RunLoop.main.run(until: .now + 0.1)
                    _ = renderer.uiImage
                    let taken = assist.occupied
                    precondition(taken.count == 3 && (!open || taken[2].width >= 204), "\(size) \(edge): \(taken)")
                    precondition(CGRect(origin: .zero, size: size).contains(taken[2])
                                 && !taken[2].intersects(taken[0]) && !taken[2].intersects(taken[1]), "\(size) \(edge): \(taken)")
                }
                assist.nudge.close()
            }
        }
    }

    /// The trackpad cursor crosses onto a monitor and its view goes away there,
    /// as when the workspace is rebuilt or the iPad becomes the monitor's pad.
    private static func linkedDisplay() {
        let manager = InputManager(), assist = InputAssist()
        var onMonitor = false, changes = 0
        var ipad = [ControlMessage](), monitor = [ControlMessage]()
        // As StreamView does: a route is bound to one session when it is installed.
        func route() {
            if onMonitor { manager.route { monitor.append($0); return true } }
            else { manager.route { ipad.append($0); return true } }
        }
        func makeView() -> InputCaptureView {
            let view = InputCaptureView(frame: CGRect(x: 0, y: 0, width: 374, height: 442))
            view.isInFront = { true }
            view.inputManager = manager
            view.canvasSize = CGSize(width: 1920, height: 1248)
            view.trackpadGestures = true
            view.trackpadMode = true
            view.adopt(OneHandPreferences(), assist: assist)
            view.trackpadLink = .init(localRect: CGRect(x: 0, y: 0, width: 1920, height: 1248),
                                      remoteRect: CGRect(x: 0, y: -1080, width: 1920, height: 1080),
                                      remoteCanvasSize: CGSize(width: 1920, height: 1080))
            view.onLinkedDisplayActive = { onMonitor = $0; changes += 1; route() }
            view.layoutIfNeeded()
            return view
        }
        func cross(_ view: InputCaptureView) -> FakeTouch {
            let touch = FakeTouch(CGPoint(x: 180, y: 400))
            view.touchesBegan([touch], with: nil)
            for step in 1...3 {
                touch.move(by: -60, after: 0.02 * Double(step))
                view.touchesMoved([touch], with: nil)
            }
            return touch
        }
        func remove(_ view: InputCaptureView) { InputCaptureViewRepresentable.dismantleUIView(view, coordinator: ()) }
        func types(_ text: String, on destination: () -> [ControlMessage]) -> Bool {
            manager.textInput(text)
            if case .textInput(text)? = destination().last { return true } else { return false }
        }
        route()

        let first = makeView()
        let touch = cross(first)
        precondition(onMonitor && changes == 1 && assist.pointerElsewhere, "The cursor did not cross")
        precondition(types("over there", on: { monitor }))
        // A button that is still down belongs to the monitor's session.
        touch.lift()
        first.touchesEnded([touch], with: nil)
        manager.mouseButton(0, pressed: true)
        let pointers = NSMutableArray()
        first.onPointerMoved = { pointers.add($0 as Any) }
        remove(first)
        precondition(!onMonitor && changes == 2 && !assist.pointerElsewhere, "Input stayed on the monitor without a view")
        precondition(types("back here", on: { ipad }), "Text still went to the monitor")
        precondition(pointers.count == 0, "A removed view moved the pointer")

        // The new view starts on the iPad. Removing the old one again, or any
        // view that never crossed, must not move a cursor that is not theirs.
        let second = makeView(), idle = makeView()
        manager.mouseMove(x: 5, y: 5)
        if case .mouseMove(5, 5, _)? = ipad.last {} else { preconditionFailure("The new view does not drive the iPad") }
        _ = cross(second)
        precondition(onMonitor && changes == 3)
        remove(first)
        remove(idle)
        precondition(onMonitor && changes == 3 && types("still there", on: { monitor }), "Another view took the cursor back")
        remove(second)
        precondition(!onMonitor && changes == 4 && types("home", on: { ipad }))
    }

    private static func pencil() {
        for trackpad in [false, true] {
            picture.trackpadMode = trackpad
            reset()
            tap(picture, pencil: true)
            expect(["pen 1", "pen 3"], "the Pencil draws")
            precondition(input.lastMove != nil && !assist.secondary.armed)
            reset()
            assist.toggleSecondary()
            tap(picture, pencil: true)
            input.cancelPendingControls()
            precondition(log.filter { !$0.hasPrefix("move") } == ["down 1", "up 1"] && !assist.secondary.armed,
                         "An armed Pencil tap is one right-click: \(log)")
            reset()
            assist.toggleSecondary()
            let slip = FakeTouch(CGPoint(x: 100, y: 200), pencil: true)
            picture.touchesBegan([slip], with: nil)
            slip.move(by: 30)
            picture.touchesMoved([slip], with: nil)
            picture.cancelInput()
            slip.lift()
            picture.touchesEnded([slip], with: nil)
            precondition(log.count == 2 && log.allSatisfy { $0.hasPrefix("move") }, "A cancelled slip only aims: \(log)")
        }
        picture.trackpadMode = false
        tap(picture, at: CGPoint(x: 90, y: 200), pencil: true)
        let drawn = input.lastMove!
        reset()
        assist.nudge.open(on: input, center: [0, 0])
        expect([], "the pad opens where the Pencil left the pointer")
        precondition(abs(CGFloat(drawn.x) - 90 * 1920 / 374) <= 1, "\(drawn)")
        tap(picture, at: CGPoint(x: 200, y: 230), pencil: true)
        precondition(!log.isEmpty && log.allSatisfy { $0.hasPrefix("move") }, "The Pencil only aims: \(log)")
        assist.nudge.close()
        reset()
        tap(picture, pencil: true)
        expect(["pen 1", "pen 3"], "closing the pad gives the Pencil back")
    }
}

private final class FakeTouch: UITouch {
    private var point: CGPoint
    private var state = UITouch.Phase.began
    private var time: TimeInterval
    private let kind: UITouch.TouchType
    private static var clock: TimeInterval = 100

    init(_ point: CGPoint, pencil: Bool = false) {
        Self.clock += 1
        (self.point, time, kind) = (point, Self.clock, pencil ? .pencil : .direct)
        super.init()
    }

    override func location(in view: UIView?) -> CGPoint { point }
    override func preciseLocation(in view: UIView?) -> CGPoint { point }
    override func azimuthAngle(in view: UIView?) -> CGFloat { 0 }
    override var altitudeAngle: CGFloat { .pi / 2 }
    override var force: CGFloat { 1 }
    override var maximumPossibleForce: CGFloat { 2 }
    override var phase: UITouch.Phase { state }
    override var timestamp: TimeInterval { time }
    override var type: UITouch.TouchType { kind }

    func move(by distance: CGFloat, after delay: TimeInterval = 0.01) {
        point.y += distance
        (state, time) = (.moved, time + delay)
    }
    func lift() { (state, time) = (.ended, time + 0.05) }
}

private final class FakeEvent: UIEvent {
    private let all: Set<UITouch>
    init(_ all: Set<UITouch>) {
        self.all = all
        super.init()
    }
    override func touches(for view: UIView) -> Set<UITouch>? { all }
    override var timestamp: TimeInterval { all.map(\.timestamp).max() ?? 0 }
}
