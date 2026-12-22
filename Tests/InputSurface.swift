// Runs the real UIKit input surfaces in a simulator against a log instead of a
// Mac. Started by Scripts/test-input-surface.sh; never part of an app target.
//   --check           run the checks, print a summary and exit
//   --show <state>    stay on one state for a screenshot
import SwiftUI
import UIKit

@main
struct InputSurfaceApp: App {
    @StateObject private var rig = Rig()

    var body: some Scene {
        WindowGroup {
            RigView(rig: rig)
                .task {
                    // Wait for the first layout and an active scene.
                    try? await Task.sleep(for: .milliseconds(1200))
                    let arguments = CommandLine.arguments
                    if arguments.contains("--check") {
                        await InputSurfaceChecks(rig: rig).run()
                        exit(0)
                    }
                    if let index = arguments.firstIndex(of: "--show"), index + 1 < arguments.count {
                        await rig.show(arguments[index + 1])
                    }
                }
        }
    }
}

@MainActor
final class Rig: ObservableObject {
    @Published var profile = ViewerProfile()
    @Published var sheet: String?
    @Published var zoom: CGFloat = 1
    @Published var offset = CGPoint.zero
    @Published var displayID: UInt32? = 1
    let session = StreamSession()
    let input = InputManager()
    let surfaces = NSHashTable<InputCaptureView>.weakObjects()
    let cursor = StreamCursorState()
    let assist = InputAssist()
    let companion = ViewerCompanion()
    var log: [ControlMessage] = []

    init() {
        session.canvasSize = CGSize(width: 1920, height: 1248)
        session.trackpadGestures = true
        session.availableDisplays = [DisplayInfo(id: 1, name: "Synthetic", width: 2940, height: 1912, scale: 2)]
        connect()
    }

    func connect() { input.sendControl = { [weak self] in self?.log.append($0) } }

    var picture: InputCaptureView { assist.picture! }
    var pad: InputCaptureView? { surfaces.allObjects.first { $0.constrainTrackpadToCanvas && $0.window != nil } }

    func cancelInput() { for surface in surfaces.allObjects { surface.cancelInput() } }

    func show(_ state: String) async {
        profile.oneHand.thumbEdge = state.contains("right") ? .right : .left
        switch state {
        case "left", "right": break
        case "armed-left", "armed-right":
            assist.toggleSecondary()
        case "nudge-left", "nudge-right", "nudge-small-right":
            profile.oneHand.nudge = true
            if state == "nudge-small-right" { session.canvasSize = CGSize(width: 1280, height: 832) }
            try? await Task.sleep(for: .milliseconds(500))
            assist.nudge.open(on: input, center: [960, 624])
        case "drag-right":
            profile.trackpad = true
            profile.oneHand.cancelDrags = true
            try? await Task.sleep(for: .milliseconds(500))
            assist.dragCancel.send = { [weak self] request in
                Task { self?.assist.dragCancel.receive(.init(id: request.id, result: .supported)) }
                return true
            }
            let finger = FakeTouch(CGPoint(x: 150, y: 300))
            picture.touchesBegan([finger], with: nil)
            try? await Task.sleep(for: .milliseconds(800))
            finger.lift()
            picture.touchesEnded([finger], with: nil)
        case "controls": sheet = "controls"
        case "record": sheet = "shortcuts"
        default: print("Unknown state \(state)")
        }
        print("SHOWING \(state)")
    }
}

private struct RigView: View {
    @ObservedObject var rig: Rig
    @ObservedObject private var session: StreamSession
    @State private var palette = false

    init(rig: Rig) {
        self.rig = rig
        session = rig.session
    }

    var body: some View {
        ZStack {
            Color(white: 0.08).ignoresSafeArea()
            ViewerWorkspace(profile: $rig.profile, showKeys: false, systemKeyboard: false, session: session,
                            input: rig.input, surfaces: rig.surfaces, cursor: rig.cursor,
                            scale: $rig.zoom, offset: $rig.offset, assist: rig.assist,
                            displayID: rig.displayID, companion: rig.companion) {
                ZStack {
                    SyntheticDesktop(canvas: session.canvasSize).scaleEffect(rig.zoom).offset(x: rig.offset.x, y: rig.offset.y)
                    InputCaptureViewRepresentable(
                        inputManager: rig.input, canvasSize: session.canvasSize, profile: rig.profile,
                        surfaces: rig.surfaces, trackpadMode: rig.profile.trackpad,
                        trackpadGestures: session.trackpadGestures, viewportScale: rig.zoom, viewportOffset: rig.offset,
                        onPointerMoved: { rig.cursor.position = $0 },
                        onViewportChanged: { (rig.zoom, rig.offset) = ($0, $1) })
                    Crosshair(cursor: rig.cursor).allowsHitTesting(false)
                }
            }
            .padding(8)
        }
        .sheet(isPresented: Binding(get: { rig.sheet == "controls" }, set: { if !$0 { rig.sheet = nil } })) {
            ViewerPreferences(hostName: "Synthetic Mac", profile: $rig.profile, watchPreviewEnabled: .constant(false),
                              assist: rig.assist)
        }
        .overlay(alignment: .top) {
            if rig.sheet == "shortcuts" {
                ViewerCommandBar(hostKey: "rig", bundleID: "", appName: "", menuPaths: [], connected: true,
                                 input: rig.input, isPresented: $palette, refresh: {}, runMenu: { _, _ in })
                    .onAppear { palette = true }
            }
        }
    }
}

private struct Crosshair: View {
    @ObservedObject var cursor: StreamCursorState

    var body: some View {
        ZStack {
            if let point = cursor.position { CursorCrosshair().frame(width: 20, height: 20).position(point) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Drawn here. No real screen is ever captured.
private struct SyntheticDesktop: View {
    let canvas: CGSize

    var body: some View {
        Canvas { context, size in
            let frame = TouchViewport(bounds: CGRect(origin: .zero, size: size), canvas: canvas, zoom: 1, offset: .zero).frame
            context.fill(Path(frame), with: .linearGradient(Gradient(colors: [.indigo, .teal]),
                                                            startPoint: frame.origin, endPoint: CGPoint(x: frame.maxX, y: frame.maxY)))
            for row in 0..<8 {
                let y = frame.minY + frame.height * (0.12 + 0.1 * CGFloat(row))
                context.fill(Path(CGRect(x: frame.minX + frame.width * 0.2, y: y, width: frame.width * 0.6, height: frame.height * 0.08)),
                             with: .color(.white.opacity(row.isMultiple(of: 2) ? 0.9 : 0.75)))
                context.draw(Text(verbatim: "Synthetic row \(row + 1)").font(.system(size: frame.height * 0.05)).foregroundColor(.black),
                             at: CGPoint(x: frame.midX, y: y + frame.height * 0.04))
            }
        }
    }
}

// MARK: - Fakes

private final class FakeTouch: UITouch {
    var point: CGPoint
    var state = UITouch.Phase.began
    var time = ProcessInfo.processInfo.systemUptime
    var kind = UITouch.TouchType.direct

    init(_ point: CGPoint) {
        self.point = point
        super.init()
    }

    override func location(in view: UIView?) -> CGPoint { point }
    override var phase: UITouch.Phase { state }
    override var timestamp: TimeInterval { time }
    override var type: UITouch.TouchType { kind }

    func move(to next: CGPoint, after delay: TimeInterval = 0.01) {
        (point, state, time) = (next, .moved, time + delay)
    }
    func lift(after delay: TimeInterval = 0.01) { (state, time) = (.ended, time + delay) }
}

private final class FakeEvent: UIEvent {
    let all: Set<UITouch>
    init(_ all: Set<UITouch>) {
        self.all = all
        super.init()
    }
    override func touches(for view: UIView) -> Set<UITouch>? { all }
    override var timestamp: TimeInterval { all.map(\.timestamp).max() ?? 0 }
}

private final class FakeKey: UIKey {
    private let code: UIKeyboardHIDUsage, text: String, flags: UIKeyModifierFlags
    init(_ code: UIKeyboardHIDUsage, _ text: String, _ flags: UIKeyModifierFlags) {
        (self.code, self.text, self.flags) = (code, text, flags)
        super.init()
    }
    required init?(coder: NSCoder) { fatalError() }
    override var keyCode: UIKeyboardHIDUsage { code }
    override var charactersIgnoringModifiers: String { text }
    override var characters: String { text }
    override var modifierFlags: UIKeyModifierFlags { flags }
}

private final class FakePress: UIPress {
    private let fake: FakeKey
    init(_ code: UIKeyboardHIDUsage, _ text: String = "", _ flags: UIKeyModifierFlags = []) {
        fake = FakeKey(code, text, flags)
        super.init()
    }
    override var key: UIKey? { fake }
}

// MARK: - Checks

@MainActor
private struct InputSurfaceChecks {
    let rig: Rig
    static var count = 0
    static var failures = 0

    private func check(_ passed: Bool, _ name: String) {
        Self.count += 1
        if !passed { Self.failures += 1 }
        print("\(passed ? "PASS" : "FAIL"): \(name)" + (passed ? "" : " — \(presses) \(moves.suffix(4))"))
    }

    private func wait(_ milliseconds: Int = 60) async { try? await Task.sleep(for: .milliseconds(milliseconds)) }

    private var presses: [String] {
        rig.log.compactMap { if case .mouseButton(let button, let down) = $0 { "\(down ? "down" : "up") \(button)" } else { nil } }
    }
    private var downs: [String] { presses.filter { $0.hasPrefix("down") } }
    private var moves: [SIMD2<Int32>] {
        rig.log.compactMap { if case .mouseMove(let x, let y, true) = $0 { SIMD2(x, y) } else { nil } }
    }
    private var keys: [String] {
        rig.log.compactMap { if case .keyEvent(let key, let bits, true) = $0 { "\(key)/\(bits)" } else { nil } }
    }
    private var scrolls: [(TrackpadPhase, Double)] {
        rig.log.compactMap { if case .trackpadScroll(_, let dy, let phase, _, _) = $0 { (phase, dy) } else { nil } }
    }
    private var wheel: [Double] {
        rig.log.compactMap { if case .mouseScroll(_, let dy) = $0 { dy } else { nil } }
    }

    /// Release copies from an earlier step are not part of the next one.
    private func reset() {
        rig.input.cancelPendingControls()
        rig.log.removeAll()
    }

    private func tap(_ view: InputCaptureView, at point: CGPoint = CGPoint(x: 120, y: 200)) {
        let finger = FakeTouch(point)
        view.touchesBegan([finger], with: nil)
        finger.lift(after: 0.05)
        view.touchesEnded([finger], with: nil)
    }

    private func slide(_ view: InputCaptureView, from start: CGPoint = CGPoint(x: 120, y: 200), by dx: CGFloat) {
        let finger = FakeTouch(start)
        view.touchesBegan([finger], with: nil)
        for step in 1...4 {
            finger.move(to: CGPoint(x: start.x + dx * CGFloat(step) / 4, y: start.y))
            view.touchesMoved([finger], with: nil)
        }
        finger.lift()
        view.touchesEnded([finger], with: nil)
    }

    private func fourFingers(_ view: InputCaptureView, rest: TimeInterval = 0.1) {
        let fingers = (0..<4).map { FakeTouch(CGPoint(x: 80 + 40 * CGFloat($0), y: 220)) }
        view.touchesBegan(Set(fingers), with: FakeEvent(Set(fingers)))
        fingers.forEach { $0.lift(after: rest) }
        view.touchesEnded(Set(fingers), with: FakeEvent(Set(fingers)))
    }

    /// Hold still until the drag lock engages, then lift.
    private func lock(_ view: InputCaptureView) async {
        let finger = FakeTouch(CGPoint(x: 120, y: 200))
        view.touchesBegan([finger], with: nil)
        await wait(650)
        finger.lift(after: 0.65)
        view.touchesEnded([finger], with: nil)
    }

    private func strip() -> ThumbStripView? {
        func find(_ view: UIView) -> ThumbStripView? {
            (view as? ThumbStripView) ?? view.subviews.lazy.compactMap(find).first
        }
        return rig.picture.window.flatMap(find)
    }

    func run() async {
        check(rig.picture.window?.windowScene?.activationState == .foregroundActive, "the scene is active")
        check(strip() == nil && rig.profile.oneHand == OneHandPreferences(), "no control is on the picture by default")
        rig.profile.oneHand.thumbEdge = .right
        rig.profile.dedicatedPad = true
        await wait(400)
        check(rig.pad != nil && rig.pad !== rig.picture && strip() != nil, "picture, separate pad and strip are on screen")

        await secondaryClicks()
        await scrollStrip()
        await nudging()
        await dragLock()
        await spotlight()
        await interruption()
        recording()
        print("Input surface: \(Self.count - Self.failures) of \(Self.count) checks passed")
        print(Self.failures == 0 ? "INPUT SURFACE OK" : "INPUT SURFACE FAILED")
    }

    private func secondaryClicks() async {
        for trackpad in [false, true] {
            rig.profile.trackpad = trackpad
            await wait(200)
            let mode = trackpad ? "trackpad" : "direct touch"
            reset()
            for _ in 0..<10 { rig.assist.toggleSecondary(); tap(rig.picture) }
            check(downs == Array(repeating: "down 1", count: 10) && !presses.contains("up 0"),
                  "\(mode): 10 armed taps are 10 secondary and 0 primary clicks")
            reset()
            tap(rig.picture)
            check(downs == ["down 0"], "\(mode): the tap after an armed one is primary")
            reset()
            rig.assist.toggleSecondary()
            slide(rig.picture, by: 60)
            check(presses.isEmpty && moves.count >= 4 && rig.assist.secondary.armed, "\(mode): a slip aims and stays armed")
            await wait(400) // Longer than the tap-and-a-half window.
            tap(rig.picture)
            check(downs == ["down 1"] && !rig.assist.secondary.armed, "\(mode): the tap after a slip is secondary")
            slide(rig.picture, by: 60)
            // Only the trackpad has tap-and-a-half. A direct slide always drags.
            check(downs == (trackpad ? ["down 1"] : ["down 1", "down 0"]),
                  "\(mode): the next slide is \(trackpad ? "not a drag" : "an ordinary drag")")
            await wait(400)
            reset()
            rig.assist.toggleSecondary()
            rig.assist.toggleSecondary()
            tap(rig.picture)
            check(downs == ["down 0"], "\(mode): cancelling restores the primary tap")
            await wait(400)
        }
        reset()
        rig.assist.toggleSecondary()
        await lock(rig.picture)
        check(!rig.assist.dragLocked && !downs.contains("down 0"), "no drag lock starts while armed")
        rig.cancelInput()
        reset()
        rig.assist.toggleSecondary()
        tap(rig.pad!)
        check(downs == ["down 1"] && !rig.assist.secondary.armed, "the separate pad shares the same arm")
        await wait(400)
        // The arm goes away under a finger that already began aiming.
        for trackpad in [false, true] {
            rig.profile.trackpad = trackpad
            await wait(200)
            reset()
            rig.assist.toggleSecondary()
            let finger = FakeTouch(CGPoint(x: 100, y: 150))
            rig.picture.touchesBegan([finger], with: nil)
            rig.cancelInput()
            finger.lift()
            rig.picture.touchesEnded([finger], with: nil)
            check(presses.isEmpty && !rig.assist.secondary.armed, "cancelInput() under an armed finger clicks nothing")
        }
    }

    private func scrollStrip() async {
        guard let strip = strip() else { return check(false, "strip") }
        func drag(_ points: [CGFloat], pause: TimeInterval = 0.01) {
            let finger = FakeTouch(CGPoint(x: 22, y: points[0]))
            strip.touchesBegan([finger], with: nil)
            for y in points.dropFirst() {
                finger.move(to: CGPoint(x: 22, y: y))
                strip.touchesMoved([finger], with: nil)
            }
            finger.lift(after: pause)
            strip.touchesEnded([finger], with: nil)
        }
        reset()
        drag([100, 96, 93, 100, 107])
        check(rig.log.isEmpty, "7 pt of movement on the strip does nothing")
        drag([150, 140, 120, 100], pause: 0.2)
        check(scrolls.first?.0 == .began && scrolls.reduce(0) { $0 + $1.1 } == -50 && scrolls.last?.0 == .ended,
              "a slow drag up scrolls 50 pt and ends")
        check(presses.isEmpty && moves.isEmpty, "the strip never clicks or moves the pointer")
        await wait(120)
        reset()
        drag([180, 150, 110, 60])
        await wait(200)
        let glided = scrolls.filter { $0.0 == .changed }.count
        check(glided > 5 && !scrolls.contains { $0.0 == .ended }, "a flick glides")
        let finger = FakeTouch(CGPoint(x: 22, y: 100))
        strip.touchesBegan([finger], with: nil)
        let stopped = rig.log.count
        await wait(20)
        check(scrolls.contains { $0.0 == .cancelled }, "touching the strip stops the glide")
        await wait(150)
        check(!scrolls.dropFirst(stopped).contains { $0.0 == .changed }, "and it stays stopped")
        strip.touchesCancelled([finger], with: nil)
        reset()
        strip.accessibilityIncrement()
        check(scrolls.first.map { $0.0 == .began && $0.1 == -120 } == true && scrolls.last?.0 == .ended,
              "the VoiceOver step is 120 pt")

        rig.session.trackpadGestures = false
        await wait(200)
        reset()
        drag([180] + (1...100).map { 180 - CGFloat($0) * 0.6 }, pause: 0.2)
        check(scrolls.isEmpty && wheel.allSatisfy { $0 == $0.rounded() && $0 != 0 } && abs(wheel.reduce(0, +) + 30) <= 1,
              "an older Mac gets whole units that add up: \(wheel.reduce(0, +))")
        rig.session.trackpadGestures = true
        await wait(200)
    }

    private func nudging() async {
        rig.profile.trackpad = false
        rig.profile.oneHand.nudge = true
        await wait(300)
        rig.connect() // A new route has no last position.
        reset()
        let nudge = rig.assist.nudge
        nudge.open(on: rig.input, center: [960, 624])
        check(nudge.isOpen && nudge.availability == .ready && moves == [[960, 624]] && rig.cursor.position != nil,
              "the pad opens at the center and shows the crosshair")
        reset()
        for _ in 0..<20 { nudge.step(.right) }
        // 2940 px at 2x is 1470 points across 1920 canvas pixels.
        let points = moves.map { Int((Double($0.x) * 1470 / 1920).rounded()) }
        check(points == Array((735 + 1)...(735 + 20)) && presses.isEmpty, "20 taps are 20 moves of one point: \(points.count)")
        reset()
        tap(rig.picture, at: CGPoint(x: 150, y: 250))
        check(presses.isEmpty && !moves.isEmpty, "a tap on the picture only aims while the pad is open")
        reset()
        nudge.click()
        check(moves.count == 2 && moves[0] == moves[1] && downs == ["down 0"], "Click presses once at the aimed pixel")
        await wait(250)
        reset()

        let arrow = NudgeArrowButton(.down, nudge: nudge)
        arrow.sendActions(for: .touchDown)
        await wait(730)
        arrow.sendActions(for: .touchUpInside)
        let held = moves.count
        check((3...5).contains(held), "holding an arrow for 0.73 s steps \(held) times")
        await wait(250)
        check(moves.count == held && arrow.accessibilityActivate() && moves.count == held + 1,
              "release stops it, and one VoiceOver activation is one step")

        // The surfaces continue from the nudged point.
        rig.profile.trackpad = true
        await wait(200)
        check(nudge.isOpen, "switching touch modes keeps the pad")
        for surface in [rig.picture, rig.pad!] {
            for _ in 0..<5 { nudge.step(.right) }
            let last = moves.last!
            reset()
            slide(surface, by: 24)
            check(moves.first.map { abs($0.x - last.x) < 260 && abs($0.y - last.y) <= 1 } == true,
                  "a slide continues from the nudged point: \(last) to \(moves.first ?? .zero)")
        }
        await wait(300)
        reset()
        tap(rig.picture)
        check(downs == ["down 0"], "a trackpad surface still taps to click with the pad open")
        nudge.close()
        rig.profile.trackpad = false
        await wait(200)
        reset()
        tap(rig.picture)
        check(downs == ["down 0"], "closing the pad restores tap to click")
        nudge.open(on: rig.input, center: [0, 0])
        rig.session.canvasSize = CGSize(width: 1280, height: 832)
        await wait(200)
        check(!nudge.isOpen && nudge.availability == .tooSmall, "a smaller picture closes the pad and disables the arrows")
        rig.session.canvasSize = CGSize(width: 1920, height: 1248)
        await wait(200)
    }

    private func dragLock() async {
        rig.profile.trackpad = true
        rig.profile.oneHand.cancelDrags = true
        await wait(200)
        rig.cancelInput()
        reset()
        let trial = rig.assist.dragCancel
        var asked = [DragCancelRequest]()
        var answer: DragCancelReply.Result? = .supported
        trial.send = { request in
            asked.append(request)
            if request.op == .check { Task { trial.receive(.init(id: request.id, result: .supported)) } }
            else if let answer { Task { trial.receive(.init(id: request.id, result: answer)) } }
            return true
        }
        await lock(rig.picture)
        check(rig.assist.dragLocked && downs == ["down 0"] && !presses.contains("up 0"), "holding still locks the drag")
        rig.assist.toggleSecondary()
        check(!rig.assist.secondary.armed, "Right-click cannot be armed over a held item")
        await wait(400)
        check(trial.phase == .offered && rig.picture.subviews.contains { $0 is UIButton }, "Cancel drag appears")
        answer = nil
        trial.cancel()
        await wait(200)
        check(trial.phase == .canceling && !presses.contains("up 0"), "waiting for the Mac keeps the item held")
        await wait(1000)
        check(trial.phase == .offered && !presses.contains("up 0") && rig.assist.dragLocked
              && rig.assist.notice == DragCancel.Outcome.unanswered.message, "no answer after a second still holds")
        answer = .sent
        trial.cancel()
        await wait(100)
        check(presses.first == "down 0" && presses.contains("up 0") && !rig.assist.dragLocked && downs.count == 1,
              "the lock clears after the Mac's answer")
        check(rig.assist.notice == String(localized: "Cancel sent. Check the Mac.")
              && !rig.picture.subviews.contains { $0 is UIButton }, "the message promises no undo")
        check(asked.filter { $0.op == .cancel }.count == 2 && Set(asked.filter { $0.op == .cancel }.map(\.id)).count == 1,
              "the retry repeats the same request")

        // The nudge pad can place a held item, and its button only drops.
        await wait(400)
        reset()
        await lock(rig.picture)
        rig.assist.nudge.open(on: rig.input, center: [0, 0])
        rig.assist.nudge.step(.left)
        check(rig.assist.dragLocked && downs == ["down 0"] && !presses.contains("up 0"), "nudging keeps the item held")
        rig.assist.nudge.click()
        check(downs == ["down 0"] && !presses.contains("up 0"), "Click never presses over a held item")
        rig.assist.drop()
        check(!rig.assist.dragLocked && downs.count == 1 && presses.contains("up 0"), "Drop releases once")
        rig.assist.nudge.close()
        await wait(400)
    }

    private func spotlight() async {
        reset()
        fourFingers(rig.picture)
        check(keys.isEmpty, "a four-finger tap does nothing by default")
        rig.profile.oneHand.spotlightTap = true
        await wait(200)
        for surface in [rig.picture, rig.pad!] {
            reset()
            fourFingers(surface)
            check(keys == ["Space/8"] && presses.isEmpty, "a four-finger tap sends one Command-Space")
        }
        reset()
        fourFingers(rig.picture, rest: 0.3)
        check(keys.isEmpty, "a longer rest does not")
        await lock(rig.picture)
        reset()
        fourFingers(rig.picture)
        check(keys.isEmpty, "not while an item is held")
        await wait(200)
        await lock(rig.picture)
        reset()
        fourFingers(rig.pad!)
        check(keys.isEmpty && rig.assist.dragLocked, "nor from the other surface")
        rig.cancelInput()
        rig.profile.trackpad = false
        await wait(200)
        reset()
        fourFingers(rig.picture)
        check(keys.isEmpty, "nor in direct touch")
    }

    /// Lane contract: cancelInput() leaves nothing armed, open, held or moving.
    private func interruption() async {
        rig.profile.trackpad = true
        rig.profile.oneHand.nudge = true
        await wait(200)
        reset()
        rig.assist.toggleSecondary()
        rig.assist.nudge.open(on: rig.input, center: [960, 624])
        rig.assist.nudge.press(.right)
        let finger = FakeTouch(CGPoint(x: 22, y: 150))
        strip()?.touchesBegan([finger], with: nil)
        finger.move(to: CGPoint(x: 22, y: 120))
        strip()?.touchesMoved([finger], with: nil)
        check(rig.assist.secondary.armed && rig.assist.nudge.isOpen && scrolls.last?.0 == .began, "everything is active")
        rig.cancelInput()
        check(!rig.assist.secondary.armed && !rig.assist.nudge.isOpen, "cancelInput() disarms and closes the pad")
        check(scrolls.last?.0 == .cancelled && presses.isEmpty, "it cancels the scroll and clicks nothing")
        let count = moves.count
        finger.move(to: CGPoint(x: 22, y: 60))
        strip()?.touchesMoved([finger], with: nil)
        await wait(600)
        check(moves.count == count && !scrolls.contains { $0.0 == .changed }, "the arrow and the strip stay stopped")

        reset()
        await lock(rig.picture)
        await wait(400)
        check(rig.assist.dragCancel.phase == .offered, "a cancellable item is held")
        rig.cancelInput()
        check(presses.contains("up 0") && downs.count == 1 && !rig.assist.dragLocked && rig.assist.dragCancel.phase == .hidden,
              "cancelInput() releases it and withdraws Cancel drag")
        reset()
        rig.assist.toggleSecondary()
        rig.displayID = 2
        await wait(200)
        check(!rig.assist.secondary.armed, "a display change disarms")
        rig.displayID = 1
        rig.assist.toggleSecondary()
        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
        check(!rig.assist.secondary.armed && presses.isEmpty, "leaving the app disarms")
    }

    private func recording() {
        reset()
        let recording = ShortcutRecording(), view = ShortcutCaptureView()
        view.recording = recording
        var saved: [ShortcutStep]?
        recording.start(replacing: [ShortcutStep("c")]) { saved = $0 }
        view.pressesBegan([FakePress(.keyboardLeftGUI, "", .command)], with: nil)
        check(recording.recorder?.pending == 8 && recording.recorder?.steps.isEmpty == true, "Command alone is only shown")
        view.pressesBegan([FakePress(.keyboardK, "k", .command)], with: nil)
        view.pressesEnded([FakePress(.keyboardK, "k", .command)], with: nil)
        view.pressesBegan([FakePress(.keyboardSpacebar, " ", .command)], with: nil)
        view.pressesEnded([FakePress(.keyboardLeftGUI)], with: nil)
        view.pressesBegan([FakePress(.keyboardA, "a")], with: nil)
        check(recording.last == .needsModifier, "a plain key is explained")
        view.pressesBegan([FakePress(.keyboardF5, "", [.alternate, .shift])], with: nil)
        check(saved == [.init("k"), .init("Space"), .init("F5", 5)], "hardware keys record three steps")
        check(rig.log.isEmpty, "recording sends nothing to the Mac")
    }
}
