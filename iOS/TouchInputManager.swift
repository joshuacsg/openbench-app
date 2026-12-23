// TouchInputManager.swift — iOS/iPadOS input capture.
//
// Translates UIKit touch, pencil, and keyboard events into InputManager
// calls. Attached to the MetalVideoView via gesture recognizers.
//
// Input mapping:
//   * Single finger drag → MouseMove (absolute coords)
//   * Single finger tap → MouseButton left click
//   * Trackpad hover → MouseMove (no click)
//   * Trackpad click / drag → MouseButton left + MouseMove
//   * Trackpad two-finger scroll → MouseScroll
//   * Two-finger tap → right click (MouseButton 1)
//   * Relative touch → tap-and-a-half drag or long-hold drag lock, edge pan while zoomed
//   * Apple Pencil → StylusSampleData (pressure, tilt, phase)
//   * Hardware keyboard → keyDown/keyUp via UIKey
//   * Software keyboard → textInput via UITextInput protocol

import Combine
import Foundation
import CoreGraphics

/// One finger can hold the button across several contacts. A stationary
/// lift only drops the button if the contact *began* with the lock on.
struct TouchDragState {
    enum Finish { case none, click, release }
    private enum Contact { case idle, pending, armed, moving, dragging, holding, repositioning }
    private var contact = Contact.idle
    private var origin = CGPoint.zero
    private var last = CGPoint.zero
    private var previousTap: TimeInterval?
    private(set) var locked = false
    var dragging: Bool { locked || contact == .dragging }

    /// While a secondary click is armed the contact only aims, so an earlier
    /// tap must not turn this slide into a tap-and-a-half drag.
    mutating func begin(at point: CGPoint, time: TimeInterval, aiming: Bool = false) {
        origin = point
        last = point
        if aiming { previousTap = nil }
        contact = previousTap.map { (0..<0.35).contains(time - $0) } == true ? .armed : .pending
        previousTap = nil
    }

    mutating func hold() -> Bool {
        guard !locked, contact == .pending || contact == .armed else { return false }
        locked = true
        contact = .holding
        return true
    }

    mutating func move(to point: CGPoint) -> CGPoint? {
        switch contact {
        case .idle: return nil
        case .pending, .armed, .holding:
            guard hypot(point.x - origin.x, point.y - origin.y) >= 6 else { return nil }
            if locked {
                contact = .repositioning
            } else {
                contact = contact == .armed ? .dragging : .moving
            }
        case .dragging, .moving, .repositioning: break
        }
        defer { last = point }
        return CGPoint(x: point.x - last.x, y: point.y - last.y)
    }

    mutating func end(at time: TimeInterval) -> Finish {
        defer { contact = .idle }
        switch contact {
        case .pending, .armed:
            if locked {
                locked = false
                return .release
            }
            previousTap = time
            return .click
        case .dragging: return .release
        case .idle, .moving, .holding, .repositioning: return .none
        }
    }

    mutating func cancel() {
        self = Self()
    }
}

/// One deliberate secondary click, shared by the picture and the separate pad.
/// It has no timeout: a silent expiry would turn the next tap into a primary click.
@MainActor
final class SecondaryClickArm: ObservableObject {
    @Published private(set) var armed = false

    func arm() {
        if !armed { armed = true }
    }

    /// Returns whether an armed click was dropped, so the caller can say so.
    @discardableResult
    func cancel() -> Bool {
        guard armed else { return false }
        armed = false
        return true
    }

    /// A refused press leaves the next tap armed.
    var buttonForTap: UInt8 { armed ? 1 : 0 }
}

/// A direct contact that aims without holding a button. Movement past the slop
/// makes it a slip, which places the pointer and never clicks.
struct AimContact {
    static let slop: CGFloat = 8
    private var origin: CGPoint?
    private var slipped = false
    var active: Bool { origin != nil }

    mutating func begin(at point: CGPoint) {
        origin = point
        slipped = false
    }

    /// Whether the pointer should follow this position.
    mutating func move(to point: CGPoint) -> Bool {
        guard let origin else { return false }
        if hypot(point.x - origin.x, point.y - origin.y) >= Self.slop { slipped = true }
        return slipped
    }

    /// Whether the contact was a tap.
    mutating func end(at point: CGPoint) -> Bool {
        guard active else { return false }
        _ = move(to: point)
        defer { self = Self() }
        return !slipped
    }

    mutating func cancel() { self = Self() }
}

/// One thumb on the scroll strip. Resting or brushing it does nothing.
struct ThumbScroll {
    static let slop: CGFloat = 8
    private var origin: CGFloat?
    private var last: CGFloat = 0
    private(set) var scrolling = false
    private var samples: [(time: TimeInterval, y: CGFloat)] = []

    mutating func begin(at y: CGFloat, time: TimeInterval) {
        self = Self()
        origin = y
        last = y
        samples = [(time, y)]
    }

    /// The first step carries the whole distance, so the slop is not lost.
    mutating func move(to y: CGFloat, time: TimeInterval) -> (dy: CGFloat, first: Bool)? {
        guard let origin else { return nil }
        samples.removeAll { time - $0.time > 0.06 }
        samples.append((time, y))
        let first = !scrolling
        if first {
            guard abs(y - origin) >= Self.slop else { return nil }
            scrolling = true
        }
        guard y != last else { return nil }
        defer { last = y }
        return (y - last, first)
    }

    /// Release speed in points per second. A pause before the lift gives 0.
    mutating func end(at time: TimeInterval) -> CGFloat {
        defer { self = Self() }
        guard scrolling, let first = samples.first, let last = samples.last,
              time - last.time <= 0.06, last.time - first.time >= 0.008 else { return 0 }
        return (last.y - first.y) / CGFloat(last.time - first.time)
    }

    mutating func cancel() { self = Self() }
}

/// The engine truncates MouseScroll to whole units. Keep the remainder for the
/// next step so that a slow drag still arrives.
struct WholeUnits {
    private var remainder = 0.0

    mutating func take(_ value: Double) -> Double {
        remainder += value
        // Ten steps of 0.1 make one unit despite binary rounding.
        let whole = (remainder + (remainder < 0 ? -1e-9 : 1e-9)).rounded(.towardZero)
        remainder -= whole
        return whole
    }
}

/// Send the final release to the route that received the press, even if
/// SwiftUI has already cleared or replaced the view's input callback.
@MainActor
struct TouchInputRoute {
    private weak var manager: InputManager?
    private let id: UUID
    private let send: @MainActor (ControlMessage) -> Void

    init?(_ manager: InputManager?) {
        guard let manager, let id = manager.routeID, let send = manager.sendControl else { return nil }
        self.manager = manager
        self.id = id
        self.send = send
    }

    func releaseButton(_ button: UInt8) {
        guard let manager, manager.routeID == id else {
            send(.mouseButton(button: button, pressed: false))
            return
        }
        manager.mouseButton(button, pressed: false)
    }

    func releaseKey(_ name: String, modifiers: UInt16) {
        guard let manager, manager.routeID == id else {
            let sent = manager.map { $0.sentKey(name, modifiers: modifiers) } ?? (name, modifiers)
            if let sent { send(.keyEvent(key: sent.key, modifiers: sent.modifiers, pressed: false)) }
            return
        }
        manager.keyUp(name, modifiers: modifiers)
    }
}

/// All pointer sources share one held button. Complete the old press
/// before switching buttons and consume its release exactly once.
@MainActor
final class TouchButtonState {
    private var held: (route: TouchInputRoute, button: UInt8)?

    func press(_ button: UInt8, on manager: InputManager?, spending arm: SecondaryClickArm? = nil) {
        release()
        guard let route = TouchInputRoute(manager) else { return }
        held = (route, button)
        let accepted = manager?.mouseButton(button, pressed: true) == true
        if button == 1, accepted { arm?.cancel() }
    }

    func release() {
        guard let held else { return }
        self.held = nil
        held.route.releaseButton(held.button)
    }
}

/// The video is aspect-fitted, scaled around the view center, then offset.
/// Keep the unclipped inverse for detecting crossings to a linked display.
struct TouchViewport {
    let bounds: CGRect
    let canvas: CGSize
    let zoom: CGFloat
    let offset: CGPoint

    var valid: Bool { bounds.width > 0 && bounds.height > 0 && canvas.width > 0 && canvas.height > 0 }
    var scale: CGFloat { valid ? min(bounds.width / canvas.width, bounds.height / canvas.height) * zoom : 1 }
    var frame: CGRect {
        guard valid else { return bounds }
        let width = canvas.width * scale, height = canvas.height * scale
        return CGRect(x: bounds.midX + offset.x - width / 2, y: bounds.midY + offset.y - height / 2,
                      width: width, height: height)
    }

    func canvasPoint(_ point: CGPoint) -> CGPoint {
        guard valid else { return point }
        return CGPoint(x: (point.x - frame.minX) / scale, y: (point.y - frame.minY) / scale)
    }

    func viewPoint(_ point: CGPoint) -> CGPoint {
        guard valid else { return point }
        return CGPoint(x: frame.minX + point.x * scale, y: frame.minY + point.y * scale)
    }

    func clampedOffset(_ proposed: CGPoint) -> CGPoint {
        let x = bounds.width * (zoom - 1) / 2, y = bounds.height * (zoom - 1) / 2
        return CGPoint(x: min(x, max(-x, proposed.x)), y: min(y, max(-y, proposed.y)))
    }

    /// UIKit supplies bounded pointer positions. With a slow gain, the
    /// system pointer could otherwise hit the edge before the host cursor.
    /// Use the remaining travel near each edge to close that gap.
    func mouseTarget(from cursor: CGPoint, previous: CGPoint, current: CGPoint, speed: CGFloat) -> CGPoint {
        func axis(_ point: CGFloat, _ last: CGFloat, _ next: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
            let delta = next - last
            guard delta != 0 else { return point }
            let edge = delta < 0 ? low : high
            let remaining = abs(edge - last)
            let margin = min(80, (high - low) / 5)
            let step = abs(delta) * speed
            guard remaining > 0, abs(edge - next) < margin else { return point + delta * speed }
            let distance = abs(edge - point)
            let travel = max(step, distance * min(1, abs(delta) / remaining))
            return point + (delta < 0 ? -travel : travel)
        }
        return CGPoint(x: axis(cursor.x, previous.x, current.x, bounds.minX, bounds.maxX),
                       y: axis(cursor.y, previous.y, current.y, bounds.minY, bounds.maxY))
    }

    /// Consume the whole step in the old transform, including overshoot.
    /// Translate both picture and cursor by exactly the same pan delta.
    func resolve(_ target: CGPoint, follow: Bool) -> (point: CGPoint, offset: CGPoint) {
        let picture = frame
        func axis(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat,
                  _ start: CGFloat, _ end: CGFloat) -> (point: CGFloat, pan: CGFloat) {
            let point = min(high, max(low, value))
            var pan: CGFloat = 0
            if follow && zoom > 1 && valid {
                let margin = min(56, (end - start) * 0.12)
                if point < start + margin {
                    pan = min(start + margin - point, max(0, start - low))
                } else if point > end - margin {
                    pan = max(end - margin - point, min(0, end - high))
                }
            }
            return (min(end, max(start, point + pan)), pan)
        }
        let x = axis(target.x, picture.minX, picture.maxX, bounds.minX, bounds.maxX)
        let y = axis(target.y, picture.minY, picture.maxY, bounds.minY, bounds.maxY)
        return (CGPoint(x: x.point, y: y.point), CGPoint(x: offset.x + x.pan, y: offset.y + y.pan))
    }
}

/// A nudge leaves the pointer on a whole canvas pixel. The way to a view point
/// and back rounds, and the wire truncates, so keep that pixel for as long as
/// the cursor still shows it.
struct PlacedPixel {
    private var pixel: CGPoint?

    /// The view point to draw the cursor at.
    mutating func place(_ pixel: CGPoint, in viewport: TouchViewport) -> CGPoint {
        self.pixel = pixel
        return viewport.viewPoint(pixel)
    }

    /// Where a click at this view point belongs, unclamped.
    func canvasPoint(_ cursor: CGPoint, in viewport: TouchViewport) -> CGPoint {
        let point = viewport.canvasPoint(cursor)
        guard let pixel, abs(point.x - pixel.x) < 0.01, abs(point.y - pixel.y) < 0.01 else { return point }
        return pixel
    }
}

#if canImport(UIKit)
import UIKit

/// A transparent overlay view that captures all touch and keyboard
/// input and forwards it to an InputManager. Sits on top of the
/// Metal video view.
public final class InputCaptureView: UIView, UIKeyInput, UIPointerInteractionDelegate {

    public weak var inputManager: InputManager? {
        willSet {
            if newValue !== inputManager || newValue?.sendControl == nil {
                suspendInput()
            }
        }
    }

    /// The video canvas dimensions (from the host's Welcome layout).
    /// Used to map UIKit points → canvas pixel coordinates.
    public var canvasSize: CGSize = .zero {
        didSet {
            guard oldValue != canvasSize else { return }
            resetTrackpadGestures()
            trackpadCursorInitialized = false
            setNeedsLayout()
        }
    }

    // Track active pencil stroke for stroke_id assignment.
    private var currentStrokeId: UInt64 = 0
    private var sampleSeq: UInt32 = 0

    // Only the owning contact may complete a click or stroke. Late
    // lifts after an interruption or mode change are harmless.
    private var primaryTouch: UITouch?
    private let pointerButton = TouchButtonState()
    private var hardwareLocation: CGPoint?

    public var dragLockEnabled: Bool = true {
        didSet {
            if !dragLockEnabled {
                cancelHold()
                if drag.locked { cancelContact() }
            }
        }
    }
    public var onDragLockChanged: ((Bool) -> Void)?
    public var followPointer: Bool = true
    public var trackingSpeed: CGFloat = 1
    /// Armed clicks, the nudge pad and the cancel-drag trial. Shared by every
    /// surface of one viewer; nil where those controls are not offered.
    var assist: InputAssist?
    /// A quick four-finger tap sends Command-Space.
    var spotlightTap = false
    private var aim = AimContact()
    /// The multi-finger sequence began while a button was held.
    private var heldAtSequenceStart = false
    private var thumbScrolling = false
    /// Set while the strip scrolls a Mac that only takes whole units.
    private var thumbUnits: WholeUnits?
    public var keyClicksEnabled: Bool = false {
        didSet {
            if keyClicksEnabled && !oldValue { KeyClicks.shared.prepare() }
        }
    }
    private var speed: CGFloat { trackingSpeed.isFinite ? min(4, max(0.25, trackingSpeed)) : 1 }

    // Two-finger direct touch scroll tracking.
    private var directScrollActive = false
    private var directScrollLastMidpoint: CGPoint?
    private var scrollSamples: [(time: TimeInterval, point: CGPoint)] = []

    // A display link retains its target. Keep the view out of that cycle
    // even if UIKit removes it without a final touch event.
    @MainActor private final class ScrollTarget: NSObject {
        weak var view: InputCaptureView?

        @objc func tick(_ link: CADisplayLink) {
            guard let view else { link.invalidate(); return }
            view.advanceScroll(link)
        }
    }

    private var scrollLink: CADisplayLink?
    private var momentum: ScrollMomentum?
    private var scrollTime: CFTimeInterval = 0
    private var phasedScroll = false

    /// A glide ends when the viewer leaves the front. Tests have no scene.
    lazy var isInFront: () -> Bool = { [weak self] in
        self?.window?.windowScene?.activationState == .foregroundActive
    }

    private func stopMomentum(_ phase: TrackpadPhase = .cancelled) {
        guard let link = scrollLink else { return }
        link.invalidate()
        scrollLink = nil
        momentum = nil
        thumbUnits = nil
        if phasedScroll {
            inputManager?.trackpadScroll(dx: 0, dy: 0, phase: phase)
        }
    }

    private func startMomentum(_ velocity: CGVector, phased: Bool) -> Bool {
        guard let flick = ScrollMomentum(velocity: velocity, phased: phased), isInFront(),
              inputManager?.sendControl != nil else { return false }
        stopMomentum()
        momentum = flick
        phasedScroll = phased
        scrollTime = CACurrentMediaTime()
        let target = ScrollTarget()
        target.view = self
        let link = CADisplayLink(target: target, selector: #selector(ScrollTarget.tick(_:)))
        scrollLink = link
        link.add(to: .main, forMode: .common)
        return true
    }

    private func advanceScroll(_ link: CADisplayLink) {
        guard link === scrollLink else { return }
        let now = CACurrentMediaTime()
        let elapsed = now - scrollTime
        guard let inputManager, inputManager.sendControl != nil, isInFront(),
              !isHidden, let step = momentum?.advance(by: elapsed) else {
            stopMomentum()
            return
        }
        scrollTime = now
        if phasedScroll {
            inputManager.trackpadScroll(dx: step.dx, dy: step.dy, phase: .changed)
        } else if thumbUnits != nil {
            let units = thumbUnits?.take(step.dy) ?? 0
            if units != 0 { inputManager.scroll(dx: 0, dy: units) }
        } else {
            inputManager.scroll(dx: step.dx, dy: step.dy)
        }
        if step.finished {
            stopMomentum(.ended)
        }
    }

    private func finishDirectScroll(at time: TimeInterval) {
        defer { scrollSamples.removeAll(keepingCapacity: true) }
        guard let first = scrollSamples.first, let last = scrollSamples.last,
              time - last.time <= 0.06, last.time - first.time >= 0.008,
              hypot(last.point.x - first.point.x, last.point.y - first.point.y) >= 4 else { return }
        let scale = 0.5 / CGFloat(last.time - first.time)
        let velocity = CGVector(dx: (last.point.x - first.point.x) * scale,
                                dy: (last.point.y - first.point.y) * scale)
        _ = startMomentum(velocity, phased: false)
    }

    /// The picture, the separate pad and the strip feed one scroll stream. A
    /// glide left on another surface would move the page under a click, and
    /// its last event would end the scroll that starts here.
    private func stopGlides() {
        stopMomentum()
        assist?.stopGlides()
    }

    /// The strip scrolls whatever is under the Mac pointer, like a finger on
    /// the page. It shares the picture's glide, so a touch on any surface or
    /// on the strip stops it and `cancelInput()` ends it.
    func thumbScroll(_ dy: CGFloat, phase: TrackpadPhase, velocity: CGFloat = 0) {
        guard let inputManager, linkedCursor == nil else { return }
        switch phase {
        case .began:
            stopGlides()
            thumbScrolling = true
            if trackpadGestures {
                inputManager.trackpadScroll(dx: 0, dy: Double(dy), phase: .began)
            } else {
                thumbUnits = WholeUnits()
                sendThumbUnits(dy)
            }
        case .changed:
            guard thumbScrolling else { return }
            if trackpadGestures {
                inputManager.trackpadScroll(dx: 0, dy: Double(dy), phase: .changed)
            } else {
                sendThumbUnits(dy)
            }
        case .ended:
            guard thumbScrolling else { return }
            thumbScrolling = false
            // Legacy wheel events use half the units of phased gestures.
            let speed = CGVector(dx: 0, dy: trackpadGestures ? velocity : velocity * 0.5)
            let units = thumbUnits
            if startMomentum(speed, phased: trackpadGestures) {
                thumbUnits = units
            } else if trackpadGestures {
                inputManager.trackpadScroll(dx: 0, dy: 0, phase: .ended)
            }
        case .cancelled:
            cancelThumbScroll()
        }
    }

    func stopGlide() { stopMomentum() }

    private func sendThumbUnits(_ dy: CGFloat) {
        let units = thumbUnits?.take(Double(dy) * 0.5) ?? 0
        if units != 0 { inputManager?.scroll(dx: 0, dy: units) }
    }

    func cancelThumbScroll() {
        guard thumbScrolling else { return }
        thumbScrolling = false
        thumbUnits = nil
        if trackpadGestures { inputManager?.trackpadScroll(dx: 0, dy: 0, phase: .cancelled) }
    }

    /// Callback invoked with the current pointer position in view
    /// coordinates whenever the trackpad/mouse moves. Used by the
    /// cursor overlay to render a local software cursor.
    /// Pass nil to hide the cursor (e.g. when direct touch begins).
    public var onPointerMoved: ((CGPoint?) -> Void)?

    /// Same events as `onPointerMoved`, but in canvas pixel coordinates.
    /// The external-monitor trackpad uses this to draw the cursor on a
    /// different screen than the one being touched.
    public var onCanvasPointerMoved: ((CGPoint?) -> Void)?

    /// A bare external-display pad has no local video to pan. Its cursor
    /// stays within the fitted canvas, even when following is enabled.
    public var constrainTrackpadToCanvas = false {
        didSet {
            guard oldValue != constrainTrackpadToCanvas else { return }
            resetTrackpadGestures()
            trackpadCursorInitialized = false
            setNeedsLayout()
        }
    }

    /// Second-screen link: another host display, arranged beside this
    /// view's canvas, that the trackpad cursor can travel onto (the
    /// external monitor while the iPad shows its own display). Both rects
    /// share one arrangement space; see DisplayArrangement.
    public struct TrackpadLink: Equatable {
        public var localRect: CGRect
        public var remoteRect: CGRect
        public var remoteCanvasSize: CGSize

        public init(localRect: CGRect, remoteRect: CGRect, remoteCanvasSize: CGSize) {
            self.localRect = localRect
            self.remoteRect = remoteRect
            self.remoteCanvasSize = remoteCanvasSize
        }
    }

    public var trackpadLink: TrackpadLink? {
        didSet {
            guard trackpadLink != oldValue else { return }
            resetTrackpadGestures()
            guard linkedCursor != nil else { return }
            // The link changed under a cursor on the linked display.
            returnFromLinkedDisplay()
        }
    }

    /// The cursor moved onto (true) or back off (false) the linked
    /// display. Called before any input meant for it is sent, so the
    /// owner can re-route the InputManager.
    public var onLinkedDisplayActive: ((Bool) -> Void)?
    /// Cursor on the linked display in its canvas pixels; nil = left it.
    public var onLinkedCursorMoved: ((CGPoint?) -> Void)?
    /// Cursor position in arrangement space while it is on the linked
    /// display; nil while it is on this view's canvas.
    private var linkedCursor: CGPoint?

    // MARK: - Viewport zoom/pan state

    /// Current zoom scale (1.0 = fit to view).
    public private(set) var viewportScale: CGFloat = 1.0
    /// Current pan offset in view coordinates.
    public private(set) var viewportOffset: CGPoint = .zero

    /// Callback when viewport transform changes (scale, offset).
    public var onViewportChanged: ((CGFloat, CGPoint) -> Void)?

    /// Set viewport from external source (e.g. minimap slider).
    public func setViewport(scale: CGFloat, offset: CGPoint) {
        guard scale.isFinite, offset.x.isFinite, offset.y.isFinite else { return }
        let anchor = viewport.canvasPoint(trackpadCursor)
        viewportScale = max(1, scale)
        viewportOffset = viewport.clampedOffset(offset)
        // Minimap changes are authoritative. Reproject without requesting
        // another pan or publishing state during a SwiftUI update.
        if trackpadCursorInitialized {
            trackpadCursor = viewport.resolve(viewport.viewPoint(anchor), follow: false).point
            setNeedsLayout()
        }
    }

    /// When set to true, becomes first responder to show the soft
    /// keyboard. When false, resigns to hide it.
    public var showKeyboard: Bool = false {
        didSet {
            guard showKeyboard != oldValue else { return }
            if showKeyboard {
                becomeFirstResponder()
            } else {
                resetKeyboardState()
                resignFirstResponder()
            }
        }
    }

    /// Input mode. `false` = touchscreen (the finger IS the cursor —
    /// absolute positioning). `true` = trackpad: the whole surface
    /// drives a relative cursor like a laptop trackpad — move, tap to
    /// click, tap-and-a-half to drag, two-finger scroll, two-finger
    /// right-click. The tracked cursor is authoritative; the host
    /// receives absolute moves to it so the two never drift.
    public var trackpadMode: Bool = false {
        didSet {
            guard trackpadMode != oldValue else { return }
            resetTrackpadGestures()
            if !trackpadMode { returnFromLinkedDisplay() }
            if trackpadMode {
                placeCursorIfNeeded()
                setNeedsLayout()
            } else {
                reportPointer(nil)
            }
        }
    }

    public var trackpadGestures = false {
        didSet {
            guard trackpadGestures != oldValue else { return }
            thumbScrolling = false
            if !trackpadGestures { inputManager?.cancelPendingTrackpadControls() }
            resetTrackpadGestures()
        }
    }

    private var gestureClassifier = TrackpadGestureClassifier()
    private var multiFingerSequence = false
    private var secondaryTapRecognizer: UITapGestureRecognizer?
    private var scrollRecognizer: UIPanGestureRecognizer?
    private var rightClickWork: DispatchWorkItem?
    private var indirectScrollActive = false

    private var usesTrackpadGestures: Bool { trackpadMode && trackpadGestures }

    private func resetTrackpadGestures(resetRecognizers: Bool = true) {
        cancelContact()
        hardwareLocation = nil
        stopMomentum()
        cancelThumbScroll()
        directScrollActive = false
        directScrollLastMidpoint = nil
        scrollSamples.removeAll(keepingCapacity: true)
        emitTrackpadActions(gestureClassifier.cancel(at: ProcessInfo.processInfo.systemUptime, size: bounds.size))
        if indirectScrollActive { inputManager?.trackpadScroll(dx: 0, dy: 0, phase: .cancelled) }
        rightClickWork?.cancel()
        rightClickWork = nil
        gestureClassifier = TrackpadGestureClassifier()
        multiFingerSequence = false
        indirectScrollActive = false
        if resetRecognizers {
            // Discard in-flight recognitions before accepting another mode.
            secondaryTapRecognizer?.isEnabled = false
            secondaryTapRecognizer?.isEnabled = !usesTrackpadGestures
            scrollRecognizer?.isEnabled = false
            scrollRecognizer?.isEnabled = true
        }
    }

    // MARK: - Setup

    public override init(frame: CGRect) {
        super.init(frame: frame)
        NotificationCenter.default.addObserver(self, selector: #selector(suspendInput),
                                               name: UIApplication.willResignActiveNotification, object: nil)
        isMultipleTouchEnabled = true
        isUserInteractionEnabled = true

        // Hide the system pointer when hovering over this view.
        addInteraction(UIPointerInteraction(delegate: self))

        // Trackpad scroll via pan gesture (two-finger scroll).
        let scrollPan = UIPanGestureRecognizer(target: self, action: #selector(handleScrollPan(_:)))
        scrollPan.allowedScrollTypesMask = .all
        scrollPan.minimumNumberOfTouches = 0
        scrollPan.maximumNumberOfTouches = 0 // only indirect (trackpad) scrolls
        addGestureRecognizer(scrollPan)
        scrollRecognizer = scrollPan

        // Right-click via two-finger tap (standard iPadOS secondary click).
        let secondaryTap = UITapGestureRecognizer(target: self, action: #selector(handleSecondaryTap(_:)))
        secondaryTap.numberOfTouchesRequired = 2
        secondaryTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        addGestureRecognizer(secondaryTap)
        secondaryTapRecognizer = secondaryTap

        // Hover gesture for pointer movement without click.
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))
        hover.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        addGestureRecognizer(hover)
        let pencilHover = UIHoverGestureRecognizer(target: self, action: #selector(handlePencilHover(_:)))
        pencilHover.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        addGestureRecognizer(pencilHover)

        // The minimap owns zoom. Keep pinch and double tap available to the host.
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Call before replacing a session's sendControl closure in place.
    public func cancelInput() { suspendInput() }

    /// The view is gone for good. A cursor it left on the linked display would
    /// keep input there, with no view left to bring it back.
    func dismantle() {
        cancelInput()
        // The view that takes over reports its own pointer.
        onPointerMoved = nil
        onCanvasPointerMoved = nil
        returnFromLinkedDisplay()
    }

    public override var isHidden: Bool {
        didSet { if isHidden && !oldValue { suspendInput() } }
    }

    public override var isUserInteractionEnabled: Bool {
        didSet { if !isUserInteractionEnabled && oldValue { suspendInput() } }
    }

    @objc private func suspendInput() {
        resetKeyboardState()
        resetTrackpadGestures()
        assist?.interrupt()
    }

    public override func willMove(toWindow newWindow: UIWindow?) {
        NotificationCenter.default.removeObserver(self, name: UIWindow.didResignKeyNotification, object: window)
        if let scene = window?.windowScene {
            NotificationCenter.default.removeObserver(self, name: UIScene.willDeactivateNotification, object: scene)
            NotificationCenter.default.removeObserver(self, name: UIScene.didDisconnectNotification, object: scene)
        }
        if window !== newWindow { suspendInput() }
        super.willMove(toWindow: newWindow)
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(suspendInput),
                                                   name: UIWindow.didResignKeyNotification, object: window)
            // A new input surface may be configured before it has a window.
            if showKeyboard && !isFirstResponder { becomeFirstResponder() }
        }
        if let scene = window?.windowScene {
            NotificationCenter.default.addObserver(self, selector: #selector(suspendInput),
                                                   name: UIScene.willDeactivateNotification, object: scene)
            NotificationCenter.default.addObserver(self, selector: #selector(suspendInput),
                                                   name: UIScene.didDisconnectNotification, object: scene)
        }
    }

    // Make this view the first responder so it receives key events.
    public override var canBecomeFirstResponder: Bool { true }

    // Tap-vs-drag disambiguation: suppress mouse moves until the touch
    // travels past this slop radius, so a tap with natural finger
    // jitter lands as a clean click instead of a 2-pixel drag (which
    // macOS happily interprets as window-move/text-select).
    private static let dragSlop: CGFloat = 8
    private var touchDownViewPoint: CGPoint?
    private var dragStarted = false

    // Trackpad mode state. The cursor lives where we last left it (not
    // under the finger); finger deltas move it, and we send the host an
    // absolute move to the tracked position.
    private var trackpadCursor: CGPoint = .zero
    private var trackpadCursorInitialized = false
    private var placed = PlacedPixel()
    private var drag = TouchDragState()
    private var holdWork: DispatchWorkItem?
    private var lockBorder: UIView?
    private var lockHint: UILabel?

    private func cancelHold() {
        holdWork?.cancel()
        holdWork = nil
    }

    private func cancelContact() {
        cancelHold()
        let wasLocked = drag.locked
        drag.cancel()
        if let pencil = primaryTouch, pencil.type == .pencil, !aim.active {
            sendStylusSample(pencil, phase: 4)
        }
        primaryTouch = nil
        touchDownViewPoint = nil
        dragStarted = false
        aim.cancel()
        pointerButton.release()
        if wasLocked { showDragLock(false) }
    }

    /// Release a locked item from a control outside this surface.
    func dropLocked() {
        guard drag.locked else { return }
        cancelContact()
    }

    private func showDragLock(_ active: Bool) {
        if active {
            let border = UIView()
            border.isUserInteractionEnabled = false
            border.layer.borderColor = UIColor.systemOrange.cgColor
            border.layer.borderWidth = 3
            border.layer.cornerRadius = 12
            addSubview(border)
            lockBorder = border

            let hint = UILabel()
            hint.font = .preferredFont(forTextStyle: .subheadline)
            hint.adjustsFontForContentSizeCategory = true
            hint.adjustsFontSizeToFitWidth = true
            hint.minimumScaleFactor = 0.65
            hint.textAlignment = .center
            hint.textColor = .white
            hint.backgroundColor = .black.withAlphaComponent(0.85)
            hint.layer.cornerRadius = 12
            hint.clipsToBounds = true
            let symbol = NSTextAttachment()
            symbol.image = UIImage(systemName: "lock.fill")?.withTintColor(.systemOrange, renderingMode: .alwaysOriginal)
            let title = NSMutableAttributedString(attachment: symbol)
            let message = String(localized: "Drag locked · Tap to release")
            title.append(NSAttributedString(string: "  " + message))
            hint.attributedText = title
            hint.accessibilityLabel = message
            border.addSubview(hint)
            lockHint = hint
            layoutDragLock()
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            UIAccessibility.post(notification: .announcement, argument: message)
        } else {
            lockBorder?.removeFromSuperview()
            lockBorder = nil
            lockHint = nil
        }
        assist?.lockChanged(active, on: self)
        onDragLockChanged?(active)
    }

    private func layoutDragLock() {
        guard let border = lockBorder, let hint = lockHint else { return }
        border.frame = bounds
        let width = min(max(0, border.bounds.width - 16), hint.intrinsicContentSize.width + 24)
        hint.frame = CGRect(x: (border.bounds.width - width) / 2, y: 10,
                            width: width, height: hint.intrinsicContentSize.height + 14)
        if let button = cancelDragButton {
            let size = button.intrinsicContentSize
            let fitted = min(max(0, bounds.width - 16), max(44, size.width))
            button.frame = CGRect(x: (bounds.width - fitted) / 2, y: hint.frame.maxY + 8,
                                  width: fitted, height: max(44, size.height))
        }
    }

    private var cancelDragButton: UIButton?

    /// The Mac confirmed that this drag can be cancelled, or is doing it now.
    func showCancelDrag(_ phase: DragCancel.Phase) {
        guard drag.locked, phase == .offered || phase == .canceling else {
            cancelDragButton?.removeFromSuperview()
            cancelDragButton = nil
            return
        }
        let button = cancelDragButton ?? {
            let button = UIButton(configuration: .filled())
            button.configuration?.baseBackgroundColor = .systemOrange
            button.configuration?.baseForegroundColor = .black
            button.titleLabel?.adjustsFontForContentSizeCategory = true
            button.addAction(UIAction { [weak self] _ in self?.assist?.dragCancel.cancel() },
                             for: .primaryActionTriggered)
            addSubview(button)
            cancelDragButton = button
            UIAccessibility.post(notification: .layoutChanged, argument: button)
            return button
        }()
        button.configuration?.title = phase == .canceling
            ? String(localized: "Canceling…") : String(localized: "Cancel drag")
        button.isEnabled = phase == .offered
        layoutDragLock()
    }

    // MARK: - Touch → Mouse

    public override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        stopGlides()
        guard let touch = touches.first(where: { $0.type == .pencil }) ?? touches.first else { return }
        if primaryTouch?.type == .pencil { return }
        if touch.type == .pencil {
            resetTrackpadGestures()
            returnFromLinkedDisplay()
            primaryTouch = touch
            if aimsOnly { beginAim(touch) } else { handlePencilBegan(touch) }
            return
        }

        if touch.type == .indirectPointer {
            cancelContact()
        } else {
            hardwareLocation = nil
        }
        if handleTrackpadGestures(touches, event: event) { return }

        // Count all active direct (finger) touches on this view.
        let directTouches = event?.touches(for: self)?.filter { $0.type == .direct } ?? []

        if directTouches.count >= 2 {
            // Two-finger direct touch → scroll mode. Cancel any pending click.
            if !directScrollActive {
                cancelContact()
                directScrollActive = true
            }
            let mid = midpoint(of: directTouches)
            directScrollLastMidpoint = mid
            scrollSamples = directTouches.count == 2 ? [(event?.timestamp ?? touch.timestamp, mid)] : []
            reportPointer(nil)
            return
        }

        if primaryTouch != nil { cancelContact() }
        primaryTouch = touch
        // Trackpad mode: relative cursor, click decided on touch-up.
        if trackpadMode, touch.type == .direct {
            trackpadTouchBegan(touch)
            return
        }
        // Absolute input (touchscreen, mouse) lands on this display.
        returnFromLinkedDisplay()

        if touch.type != .indirectPointer, aimsOnly {
            beginAim(touch)
            return
        }
        let viewPt = touch.location(in: self)
        touchDownViewPoint = viewPt
        dragStarted = false
        let indirect = touch.type == .indirectPointer
        let point = indirect ? mousePoint(viewPt) : viewPt
        let button: UInt8 = indirect && event?.buttonMask.contains(.secondary) == true ? 1 : 0
        sendMove(mapToCanvas(point))
        pointerButton.press(button, on: inputManager)
        if indirect {
            reportPointer(point)
        } else {
            reportPointer(nil)
        }
    }

    public override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = primaryTouch.flatMap({ touches.contains($0) ? $0 : nil }) ?? touches.first else { return }

        if aim.active, touch === primaryTouch {
            let point = touch.preciseLocation(in: self)
            if aim.move(to: point) { aimPointer(at: point) }
            return
        }
        if primaryTouch?.type == .pencil || touch.type == .pencil {
            guard touch === primaryTouch else { return }
            handlePencilMoved(touch, event: event)
            return
        }

        guard primaryTouch != nil || multiFingerSequence || directScrollActive else { return }
        if handleTrackpadGestures(touches, event: event) { return }

        let directTouches = event?.touches(for: self)?.filter { $0.type == .direct } ?? []

        // Two-finger direct touch → scroll via midpoint delta.
        if directScrollActive, touch.type == .direct {
            guard directTouches.count >= 2 else { return }
            let mid = midpoint(of: directTouches)
            if let last = directScrollLastMidpoint {
                let dx = mid.x - last.x
                let dy = mid.y - last.y
                inputManager?.scroll(dx: Double(dx) * 0.5, dy: Double(dy) * 0.5)
                if directTouches.count == 2, mid != last {
                    let time = event?.timestamp ?? touch.timestamp
                    scrollSamples.removeAll { time - $0.time > 0.06 }
                    scrollSamples.append((time, mid))
                }
            }
            directScrollLastMidpoint = mid
            return
        }

        guard touch === primaryTouch else { return }
        if trackpadMode, touch.type == .direct {
            trackpadTouchMovedHandler(touch)
            return
        }

        let viewPt = touch.location(in: self)
        if !dragStarted && touch.type != .indirectPointer {
            guard let start = touchDownViewPoint,
                  hypot(viewPt.x - start.x, viewPt.y - start.y) >= Self.dragSlop else {
                return // still within tap jitter — hold position
            }
            dragStarted = true
        }
        moveAbsoluteTouch(touch, at: viewPt)
    }

    public override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = primaryTouch.flatMap({ touches.contains($0) ? $0 : nil }) ?? touches.first else { return }

        if aim.active, touch === primaryTouch {
            finishAim(touch)
            return
        }
        if primaryTouch?.type == .pencil || touch.type == .pencil {
            guard touch === primaryTouch else { return }
            handlePencilEnded(touch)
            return
        }

        guard primaryTouch != nil || multiFingerSequence || directScrollActive else { return }
        if handleTrackpadGestures(touches, event: event) { return }

        // Check remaining active direct touches.
        let remaining = event?.touches(for: self)?
            .filter { $0.type == .direct && $0.phase != .ended && $0.phase != .cancelled } ?? []

        if directScrollActive, touch.type == .direct {
            // Consume the trailing finger so it cannot generate a tap.
            if remaining.count < 2 {
                if directScrollLastMidpoint != nil {
                    finishDirectScroll(at: event?.timestamp ?? touch.timestamp)
                }
                directScrollActive = !remaining.isEmpty
                directScrollLastMidpoint = nil
            } else {
                directScrollLastMidpoint = midpoint(of: remaining)
                scrollSamples.removeAll(keepingCapacity: true)
            }
            return
        }

        guard touch === primaryTouch else { return }
        if trackpadMode, touch.type == .direct {
            trackpadTouchEnded(touch)
            return
        }

        if dragStarted || touch.type == .indirectPointer {
            moveAbsoluteTouch(touch, at: touch.location(in: self))
        }
        cancelContact()
    }

    /// A direct contact, finger or Pencil, places the pointer without a button
    /// while a right-click is armed or the nudge pad waits for its own Click.
    private var aimsOnly: Bool {
        guard let assist else { return false }
        return assist.secondary.armed || (assist.nudge.isOpen && !trackpadMode)
    }

    private func beginAim(_ touch: UITouch) {
        let point = touch.preciseLocation(in: self)
        aim.begin(at: point)
        aimPointer(at: point)
    }

    private func finishAim(_ touch: UITouch) {
        let point = touch.preciseLocation(in: self)
        let tapped = aim.end(at: point)
        aimPointer(at: point)
        primaryTouch = nil // No stroke began, so a Pencil has none to cancel.
        // The arm may have been cancelled during this contact.
        if tapped, let secondary = assist?.secondary, secondary.armed {
            pointerButton.press(secondary.buttonForTap, on: inputManager, spending: secondary)
        }
        cancelContact()
    }

    private func aimPointer(at point: CGPoint) {
        sendMove(mapToCanvas(point))
        reportPointer(point)
    }

    private func moveAbsoluteTouch(_ touch: UITouch, at location: CGPoint) {
        let indirect = touch.type == .indirectPointer
        let point = indirect ? mousePoint(location) : location
        sendMove(mapToCanvas(point))
        if indirect { reportPointer(point) }
    }

    public override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let pencil = primaryTouch, pencil.type == .pencil, !touches.contains(pencil) { return }
        // A UIKit recognizer may itself own this cancellation.
        resetTrackpadGestures(resetRecognizers: false)
    }

    // MARK: - Trackpad mode (relative cursor)

    /// Returns true while a multi-finger sequence owns the touch stream,
    /// including its last remaining finger (which must not move/click).
    private func handleTrackpadGestures(_ touches: Set<UITouch>, event: UIEvent?) -> Bool {
        guard usesTrackpadGestures else { return false }
        guard touches.contains(where: { $0.type == .direct }) else {
            return multiFingerSequence || indirectScrollActive
        }
        let all = event?.touches(for: self)?.filter { $0.type == .direct } ?? Array(touches)
        let active = all.filter { $0.phase != .ended && $0.phase != .cancelled }
        let lifted = touches.filter { $0.type == .direct && ($0.phase == .ended || $0.phase == .cancelled) }
        let time = touches.map(\.timestamp).max() ?? 0
        func snapshot(_ touch: UITouch) -> TrackpadGestureClassifier.Touch {
            .init(id: ObjectIdentifier(touch).hashValue, point: touch.location(in: self))
        }
        if (active.count >= 2 || indirectScrollActive) && !multiFingerSequence {
            multiFingerSequence = true
            heldAtSequenceStart = drag.dragging || inputManager?.holdsButton == true
            cancelContact()
        }
        emitTrackpadActions(gestureClassifier.update(active.map(snapshot), lifted: lifted.map(snapshot),
                                                     at: time, size: bounds.size))
        rightClickWork?.cancel()
        if let deadline = gestureClassifier.rightClickDeadline, let routeID = inputManager?.routeID {
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.usesTrackpadGestures, self.inputManager?.routeID == routeID else { return }
                self.emitTrackpadActions(self.gestureClassifier.flush(at: deadline))
            }
            rightClickWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline - time), execute: work)
        }
        let handled = multiFingerSequence
        if active.isEmpty { multiFingerSequence = false }
        return handled
    }

    private func emitTrackpadActions(_ actions: [TrackpadGestureClassifier.Action]) {
        for action in actions {
            switch action {
            case .scroll(let phase, let dx, let dy, let vx, let vy):
                // Extend the same stream through deceleration. Send one
                // zero-velocity terminal edge to avoid a second host fling.
                if phase == .ended,
                   startMomentum(CGVector(dx: CGFloat(vx), dy: CGFloat(vy)), phased: true) {
                    continue
                }
                stopMomentum()
                if phase == .began { assist?.picture?.cancelThumbScroll() }
                inputManager?.trackpadScroll(dx: dx, dy: dy, phase: phase)
            case .gesture(let kind, let phase, let delta, let velocity):
                stopMomentum()
                inputManager?.trackpadGesture(kind, phase: phase, delta: delta, velocity: velocity)
            case .rightClick:
                stopMomentum()
                guard !drag.dragging, primaryTouch == nil else { continue }
                sendMove(cursorCanvasPoint)
                pointerButton.press(1, on: inputManager, spending: assist?.secondary)
                pointerButton.release()
            case .lookUp:
                stopMomentum()
                inputManager?.keyDown("d", modifiers: 10)
                inputManager?.keyUp("d", modifiers: 10)
            case .fourFingerTap:
                // Command-Space during a drag could drop the item elsewhere.
                guard spotlightTap, !heldAtSequenceStart, inputManager?.holdsButton == false else { continue }
                stopMomentum()
                inputManager?.keyDown("Space", modifiers: 8)
                inputManager?.keyUp("Space", modifiers: 8)
            }
        }
    }

    private func trackpadTouchBegan(_ touch: UITouch) {
        placeCursorIfNeeded()
        let aiming = assist?.secondary.armed == true
        drag.begin(at: touch.location(in: self), time: touch.timestamp, aiming: aiming)
        if linkedCursor == nil { reportPointer(trackpadCursor) }
        guard dragLockEnabled, !aiming, !drag.locked, let routeID = inputManager?.routeID else { return }
        let work = DispatchWorkItem { [weak self, weak touch] in
            guard let self, let touch, self.primaryTouch === touch,
                  self.assist?.secondary.armed != true,
                  self.trackpadMode, self.dragLockEnabled,
                  self.window?.windowScene?.activationState == .foregroundActive,
                  self.inputManager?.routeID == routeID,
                  self.drag.hold() else { return }
            self.pressAtCursor()
            self.showDragLock(true)
        }
        holdWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private func pressAtCursor(_ button: UInt8 = 0, spending arm: SecondaryClickArm? = nil) {
        sendMove(cursorCanvasPoint)
        pointerButton.press(button, on: inputManager, spending: arm)
    }

    /// Another control moved the Mac pointer. Continue from there instead of
    /// jumping back on the next slide.
    func adoptCursor(canvas point: CGPoint) {
        guard viewport.valid, linkedCursor == nil else { return }
        trackpadCursor = placed.place(point, in: viewport)
        trackpadCursorInitialized = true
        hardwareLocation = nil
    }

    private func trackpadTouchMovedHandler(_ touch: UITouch) {
        let wasDragging = drag.dragging
        guard let delta = drag.move(to: touch.location(in: self)), delta != .zero else { return }
        cancelHold()
        if !wasDragging && drag.dragging { pressAtCursor() }
        let gain = 1.6 * speed
        let step = CGPoint(x: delta.x * gain, y: delta.y * gain)
        if let link = trackpadLink, moveAcrossLink(step, link) { return }
        moveLocalCursor(to: CGPoint(x: trackpadCursor.x + step.x, y: trackpadCursor.y + step.y))
    }

    private func moveLocalCursor(to target: CGPoint) {
        resolveCursor(target)
        sendMove(mapToCanvas(trackpadCursor))
        reportPointer(trackpadCursor)
    }

    private func resolveCursor(_ target: CGPoint) {
        let follow = followPointer && !constrainTrackpadToCanvas && onViewportChanged != nil
        let result = viewport.resolve(target, follow: follow)
        trackpadCursor = result.point
        trackpadCursorInitialized = true
        if result.offset != viewportOffset {
            viewportOffset = result.offset
            onViewportChanged?(viewportScale, viewportOffset)
        }
    }

    private func trackpadTouchEnded(_ touch: UITouch) {
        cancelHold()
        // UIKit may deliver the last displacement only on lift.
        trackpadTouchMovedHandler(touch)
        primaryTouch = nil
        let wasLocked = drag.locked
        switch drag.end(at: touch.timestamp) {
        case .none: break
        case .click:
            let button = assist?.secondary.buttonForTap ?? 0
            pressAtCursor(button, spending: assist?.secondary)
            pointerButton.release()
            // Only a primary click can start a tap-and-a-half drag.
            if button != 0 { drag.cancel() }
        case .release:
            pointerButton.release()
            if wasLocked { showDragLock(false) }
        }
    }

    /// Fan a pointer position (view coordinates, nil = hide) out to the
    /// view-space and canvas-space observers.
    private func reportPointer(_ viewPoint: CGPoint?) {
        onPointerMoved?(viewPoint)
        onCanvasPointerMoved?(viewPoint.map(mapToCanvas))
    }

    /// The tracked cursor in the canvas pixels of whichever display it
    /// is on (input is routed to that display's session).
    private var cursorCanvasPoint: CGPoint {
        if let linkedCursor, let link = trackpadLink {
            return remoteCanvasPoint(linkedCursor, link)
        }
        return clampToCanvas(placed.canvasPoint(trackpadCursor, in: viewport))
    }

    /// Arrangement units per canvas pixel of this view's canvas.
    private func arrangementScale(_ link: TrackpadLink) -> CGFloat {
        canvasSize.width > 0 ? link.localRect.width / canvasSize.width : 1
    }

    private func remoteCanvasPoint(_ p: CGPoint, _ link: TrackpadLink) -> CGPoint {
        CGPoint(
            x: (p.x - link.remoteRect.minX) * link.remoteCanvasSize.width / link.remoteRect.width,
            y: (p.y - link.remoteRect.minY) * link.remoteCanvasSize.height / link.remoteRect.height
        )
    }

    /// Move the cursor by `step` (view points) across the link. Returns
    /// false when the move stays on this view's canvas, for the regular
    /// clamped path. A held button never crosses: the drag would be
    /// split across two host connections.
    private func moveAcrossLink(_ step: CGPoint, _ link: TrackpadLink) -> Bool {
        guard canvasSize.width > 0, canvasSize.height > 0,
              link.localRect.width > 0, link.remoteRect.width > 0, link.remoteRect.height > 0 else { return false }
        let scale = arrangementScale(link)

        if let current = linkedCursor {
            // Finger travel keeps the feel it has on this canvas.
            let perPoint = scale / max(viewport.scale, 0.0001)
            var p = CGPoint(x: current.x + step.x * perPoint, y: current.y + step.y * perPoint)
            if !drag.dragging, !link.remoteRect.contains(p), link.localRect.contains(p) {
                let canvasPt = CGPoint(x: (p.x - link.localRect.minX) / scale,
                                       y: (p.y - link.localRect.minY) / scale)
                returnFromLinkedDisplay()
                moveLocalCursor(to: viewport.viewPoint(canvasPt))
                return true
            }
            let r = link.remoteRect
            p.x = min(max(p.x, r.minX), r.maxX - 0.01)
            p.y = min(max(p.y, r.minY), r.maxY - 0.01)
            linkedCursor = p
            sendLinkedCursor(link)
            return true
        }

        guard !drag.dragging else { return false }
        let candidate = viewport.canvasPoint(CGPoint(x: trackpadCursor.x + step.x, y: trackpadCursor.y + step.y))
        // Closed bounds: a cursor resting on the far edge (where the
        // clamp leaves it) must cross only by moving past it.
        let leftCanvas = candidate.x < 0 || candidate.y < 0
            || candidate.x > canvasSize.width || candidate.y > canvasSize.height
        let p = CGPoint(x: link.localRect.minX + candidate.x * scale,
                        y: link.localRect.minY + candidate.y * scale)
        guard leftCanvas, link.remoteRect.contains(p) else { return false }
        reportPointer(nil)
        linkedCursor = p
        stopMomentum()
        resetKeyboardState()
        assist?.linkedDisplay(true)
        onLinkedDisplayActive?(true)
        sendLinkedCursor(link)
        return true
    }

    private func sendLinkedCursor(_ link: TrackpadLink) {
        guard let linkedCursor else { return }
        let pos = remoteCanvasPoint(linkedCursor, link)
        sendMove(pos)
        onLinkedCursorMoved?(pos)
    }

    /// Bring the cursor (and input routing) back to this view's canvas.
    private func returnFromLinkedDisplay() {
        guard linkedCursor != nil else { return }
        stopMomentum()
        linkedCursor = nil
        onLinkedCursorMoved?(nil)
        resetKeyboardState()
        assist?.linkedDisplay(false)
        onLinkedDisplayActive?(false)
        if trackpadMode { reportPointer(trackpadCursor) }
    }

    private func placeCursorIfNeeded() {
        guard !trackpadCursorInitialized, viewport.valid else { return }
        trackpadCursor = viewport.resolve(CGPoint(x: bounds.midX, y: bounds.midY), follow: false).point
        trackpadCursorInitialized = true
    }

    private var lastBounds: CGRect = .zero

    public override func layoutSubviews() {
        super.layoutSubviews()
        layoutDragLock()
        if bounds != lastBounds {
            if trackpadCursorInitialized && !lastBounds.isEmpty {
                let old = TouchViewport(bounds: lastBounds, canvas: canvasSize, zoom: viewportScale, offset: viewportOffset)
                trackpadCursor = viewport.viewPoint(old.canvasPoint(trackpadCursor))
            }
            lastBounds = bounds
            hardwareLocation = nil
        }
        guard trackpadMode, viewport.valid, linkedCursor == nil else { return }
        placeCursorIfNeeded()
        trackpadCursor = viewport.resolve(trackpadCursor, follow: false).point
        reportPointer(trackpadCursor)
    }

    /// Midpoint of a set of touches in view coordinates.
    private func midpoint(of touches: [UITouch]) -> CGPoint {
        var x: CGFloat = 0, y: CGFloat = 0
        for t in touches {
            let pt = t.location(in: self)
            x += pt.x; y += pt.y
        }
        let n = CGFloat(touches.count)
        return CGPoint(x: x / n, y: y / n)
    }

    // MARK: - Trackpad / mouse pointer

    /// Hide the system pointer when it hovers over this view so the
    /// remote desktop cursor is the only one visible.
    public func pointerInteraction(
        _ interaction: UIPointerInteraction,
        styleFor region: UIPointerRegion
    ) -> UIPointerStyle? {
        return UIPointerStyle.hidden()
    }

    // Default mouse motion stays 1:1 with UIKit. With a custom gain,
    // integrate deltas from hover through down/drag/up without a click jump.
    private func mousePoint(_ location: CGPoint) -> CGPoint {
        defer { hardwareLocation = location }
        if let last = hardwareLocation, speed != 1 {
            resolveCursor(viewport.mouseTarget(from: trackpadCursor, previous: last, current: location, speed: speed))
        } else {
            trackpadCursor = viewport.resolve(location, follow: false).point
            trackpadCursorInitialized = true
        }
        return trackpadCursor
    }

    private var canHover: Bool {
        primaryTouch == nil && !drag.locked && !multiFingerSequence && !directScrollActive && !indirectScrollActive
    }

    @objc private func handleHover(_ gesture: UIHoverGestureRecognizer) {
        guard canHover else { return }
        guard gesture.state == .changed || gesture.state == .began else {
            if gesture.state == .cancelled { hardwareLocation = nil }
            return
        }
        returnFromLinkedDisplay()
        let point = mousePoint(gesture.location(in: self))
        sendMove(mapToCanvas(point))
        reportPointer(point)
    }

    @objc private func handlePencilHover(_ gesture: UIHoverGestureRecognizer) {
        guard canHover else { return }
        guard gesture.state == .changed || gesture.state == .began else {
            reportPointer(trackpadMode && linkedCursor == nil ? trackpadCursor : nil)
            return
        }
        hardwareLocation = nil
        returnFromLinkedDisplay()
        let point = gesture.location(in: self)
        sendMove(mapToCanvas(point))
        reportPointer(point)
    }

    /// Two-finger trackpad scroll → MouseScroll.
    @objc private func handleScrollPan(_ gesture: UIPanGestureRecognizer) {
        stopGlides()
        guard gesture.isEnabled, primaryTouch?.type != .pencil else { return }
        if gesture.state == .began { cancelContact() }
        let translation = gesture.translation(in: self)
        // Reset so we get deltas, not cumulative offset.
        gesture.setTranslation(.zero, in: self)
        if usesTrackpadGestures {
            switch gesture.state {
            case .began, .changed:
                guard translation != .zero else { return }
                inputManager?.trackpadScroll(dx: Double(translation.x), dy: Double(translation.y),
                                             phase: indirectScrollActive ? .changed : .began)
                indirectScrollActive = true
            case .ended, .cancelled, .failed:
                guard indirectScrollActive else { return }
                let velocity = gesture.velocity(in: self)
                let phase: TrackpadPhase = gesture.state == .ended ? .ended : .cancelled
                inputManager?.trackpadScroll(dx: Double(translation.x), dy: Double(translation.y), phase: phase,
                                             vx: Double(velocity.x), vy: Double(velocity.y))
                indirectScrollActive = false
            default:
                break
            }
        } else {
            inputManager?.scroll(dx: Double(translation.x) * 0.5, dy: Double(translation.y) * 0.5)
        }
    }

    /// Two-finger tap → right click. In trackpad mode the click lands at
    /// the tracked cursor (not the fingers); in touchscreen mode it
    /// lands where the fingers tapped.
    @objc private func handleSecondaryTap(_ gesture: UITapGestureRecognizer) {
        stopMomentum()
        guard gesture.state == .recognized, !usesTrackpadGestures, primaryTouch?.type != .pencil else { return }
        cancelContact()
        let pos = trackpadMode
            ? cursorCanvasPoint
            : mapToCanvas(gesture.location(in: self))
        sendMove(pos)
        pointerButton.press(1, on: inputManager, spending: assist?.secondary)
        pointerButton.release()
    }

    // MARK: - Apple Pencil → Stylus samples

    private func handlePencilBegan(_ touch: UITouch) {
        reportPointer(nil)
        currentStrokeId += 1
        sampleSeq = 0
        sendStylusSample(touch, phase: 1) // Begin
    }

    private func handlePencilMoved(_ touch: UITouch, event: UIEvent?) {
        // Coalesced touches give us the full 240 Hz stream.
        if let coalesced = event?.coalescedTouches(for: touch) {
            for t in coalesced {
                sendStylusSample(t, phase: 2) // Move
            }
        } else {
            sendStylusSample(touch, phase: 2)
        }

        // Predicted touches for local rendering (not sent to host
        // for injection — the host filters predicted=true).
        if let predicted = event?.predictedTouches(for: touch) {
            for t in predicted {
                sendStylusSample(t, phase: 2, predicted: true)
            }
        }
    }

    private func handlePencilEnded(_ touch: UITouch) {
        sendStylusSample(touch, phase: 3) // End
        primaryTouch = nil
    }

    private func sendStylusSample(_ touch: UITouch, phase: UInt8, predicted: Bool = false) {
        let pos = mapToCanvas(touch.preciseLocation(in: self))
        let sample = StylusSampleData(
            strokeId: currentStrokeId,
            seq: sampleSeq,
            phase: phase,
            x: Float(pos.x),
            y: Float(pos.y),
            pressure: phase >= 3 ? 0 : Float(min(1, max(0, touch.force / max(touch.maximumPossibleForce, 0.001)))),
            // Convert altitude/azimuth into the wire's normalized tilt
            // vector: magnitude = zenith / 90°, decomposed by azimuth.
            tiltX: cos(Float(touch.azimuthAngle(in: self)))
                * max(0, min(1, (Float.pi / 2 - Float(touch.altitudeAngle)) / (Float.pi / 2))),
            tiltY: sin(Float(touch.azimuthAngle(in: self)))
                * max(0, min(1, (Float.pi / 2 - Float(touch.altitudeAngle)) / (Float.pi / 2))),
            predicted: predicted,
            timestampUs: UInt64(touch.timestamp * 1_000_000)
        )
        sampleSeq += 1
        inputManager?.stylus(sample)
    }

    // MARK: - Hardware keyboard chords (pressesBegan)
    //
    // Plain typing flows through UIKeyInput.insertText below; presses
    // handle what insertText can't see — modifier chords (⌘C, ⌃A…) and
    // non-text keys (arrows, Esc, F-keys). The host injects them as
    // CGEvents with real keycodes + flags.

    static func modifierBits(_ flags: UIKeyModifierFlags) -> UInt16 {
        var bits: UInt16 = 0
        if flags.contains(.shift) { bits |= 1 }
        if flags.contains(.control) { bits |= 2 }
        if flags.contains(.alternate) { bits |= 4 }
        if flags.contains(.command) { bits |= 8 }
        return bits
    }

    // MARK: - Hardware keyboard (via UIKeyInput)

    /// Keep the system's selected input mode across remote keyboard openings.
    /// No hostname, typed text or other personal data goes into this identifier.
    public override var textInputContextIdentifier: String? { "FastPort.RemoteKeyboard" }

    /// The keyboard to open first. nil leaves that to the identifier above.
    public var keyboardLanguage: String? {
        didSet { if keyboardLanguage != oldValue, isFirstResponder { reloadInputViews() } }
    }
    public override var textInputMode: UITextInputMode? {
        KeyboardLanguage.mode(for: keyboardLanguage) ?? super.textInputMode
    }

    public var keyboardAppearance: UIKeyboardAppearance = .dark
    public var autocorrectionType: UITextAutocorrectionType = .no
    public var autocapitalizationType: UITextAutocapitalizationType = .none
    public var spellCheckingType: UITextSpellCheckingType = .no
    public var smartDashesType: UITextSmartDashesType = .no
    public var smartQuotesType: UITextSmartQuotesType = .no
    public var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    public var hasText: Bool { true }

    public func insertText(_ text: String) {
        if keyClicksEnabled, let character = text.first, text.count == 1 {
            switch character {
            case "\n", "\r": KeyClicks.shared.play(.enter)
            case " ": KeyClicks.shared.play(.space)
            default: KeyClicks.shared.play(.character(character))
            }
        }
        // Return arrives as insertText("\n") from UIKeyInput — send it
        // as a real Enter keypress (the host's text path can't type
        // control characters; see flux-input TextInput handling).
        if text == "\n" || text == "\r" {
            tapKey("Enter")
            return
        }
        if pendingModifiers != 0 {
            // The host takes a physical key name for a chord. Keep IME
            // commits, emoji and multi-character inserts on the text path.
            if text.utf8.count == 1, let byte = text.utf8.first, (32...126).contains(byte) {
                tapKey(text.lowercased())
                return
            }
            pendingModifiers = 0
        }
        inputManager?.textInput(text)
    }

    public func deleteBackward() {
        if keyClicksEnabled { KeyClicks.shared.play(.delete) }
        tapKey("Backspace")
    }

    // MARK: - Soft-keyboard key bar
    //
    // The on-screen keyboard has no arrows, Esc or Tab. This bar rides
    // on top of it (inputAccessoryView); arrows auto-repeat while held,
    // like a hardware key.

    private static let keyBarKeys: [(title: String, key: String, repeats: Bool)] = [
        ("esc", "Escape", false),
        ("tab", "Tab", false),
        ("←", "ArrowLeft", true),
        ("↓", "ArrowDown", true),
        ("↑", "ArrowUp", true),
        ("→", "ArrowRight", true),
    ]

    // A modifier is local until the next key. Never leave a modifier
    // pressed on the host if the keyboard disappears mid-shortcut.
    private var modifierButtons: [UIButton] = []
    private var pendingModifiers: UInt16 = 0 {
        didSet {
            for button in modifierButtons {
                let selected = pendingModifiers & UInt16(button.tag) != 0
                button.isSelected = selected
                button.accessibilityValue = selected ? String(localized: "On") : String(localized: "Off")
            }
        }
    }

    @objc private func toggleModifier(_ sender: UIButton) {
        if keyClicksEnabled { KeyClicks.shared.play(.modifier) }
        pendingModifiers ^= UInt16(sender.tag)
    }

    private var heldKeys: [UIKeyboardHIDUsage: (route: TouchInputRoute, name: String, bits: UInt16)] = [:]

    private func resetKeyboardState() {
        let releases = heldKeys.values
        heldKeys.removeAll()
        for key in releases {
            key.route.releaseKey(key.name, modifiers: key.bits)
        }
        pendingModifiers = 0
        keyRepeatTask?.cancel()
        keyRepeatTask = nil
    }

    private var keyRepeatTask: Task<Void, Never>?
    private lazy var keyBar: UIView = makeKeyBar()

    public override var inputAccessoryView: UIView? { keyBar }

    private func makeKeyBar() -> UIView {
        let bar = UIInputView(
            frame: CGRect(x: 0, y: 0, width: 0, height: 106),
            inputViewStyle: .keyboard
        )
        // The accessory can be shown on its own with a hardware keyboard.
        // Give it a real surface independent of the underlying video frame.
        bar.overrideUserInterfaceStyle = .dark
        bar.backgroundColor = UIColor(white: 0.09, alpha: 1)
        let stack = UIStackView()
        stack.axis = .horizontal
        stack.spacing = 6
        stack.distribution = .fillEqually
        stack.translatesAutoresizingMaskIntoConstraints = false
        for (index, entry) in Self.keyBarKeys.enumerated() {
            var config = UIButton.Configuration.gray()
            config.title = entry.title
            config.baseForegroundColor = .white
            config.contentInsets = .init(top: 0, leading: 2, bottom: 0, trailing: 2)
            let button = UIButton(configuration: config)
            if entry.key == "Escape" { button.accessibilityLabel = String(localized: "Escape") }
            if entry.key == "Tab" { button.accessibilityLabel = String(localized: "Tab") }
            button.tag = index
            button.addTarget(self, action: #selector(keyBarDown(_:)), for: .touchDown)
            button.addTarget(self, action: #selector(keyBarUp(_:)),
                             for: [.touchUpInside, .touchUpOutside, .touchCancel])
            stack.addArrangedSubview(button)
        }
        let modifiers = UIStackView()
        modifiers.spacing = 6
        modifiers.distribution = .fillEqually
        for (symbol, name, bit) in [("⌃", String(localized: "Control"), 2), ("⌥", String(localized: "Option"), 4),
                                     ("⇧", String(localized: "Shift"), 1), ("⌘", String(localized: "Command"), 8)] {
            var config = UIButton.Configuration.gray()
            config.title = symbol
            let button = UIButton(configuration: config)
            button.tag = bit
            button.configurationUpdateHandler = { button in
                var style: UIButton.Configuration = button.isSelected ? .filled() : .gray()
                style.title = symbol
                style.baseForegroundColor = .white
                style.baseBackgroundColor = button.isSelected ? .systemBlue : .darkGray
                button.configuration = style
            }
            button.accessibilityLabel = name
            button.accessibilityHint = String(localized: "Applies to the next key")
            button.addTarget(self, action: #selector(toggleModifier(_:)), for: .primaryActionTriggered)
            modifierButtons.append(button)
            modifiers.addArrangedSubview(button)
        }
        let rows = UIStackView(arrangedSubviews: [modifiers, stack])
        rows.axis = .vertical
        rows.spacing = 6
        rows.distribution = .fillEqually
        rows.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(rows)
        NSLayoutConstraint.activate([
            rows.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 8),
            rows.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -8),
            rows.topAnchor.constraint(equalTo: bar.topAnchor, constant: 6),
            rows.bottomAnchor.constraint(equalTo: bar.bottomAnchor, constant: -6),
        ])
        return bar
    }

    @objc private func keyBarDown(_ sender: UIButton) {
        let entry = Self.keyBarKeys[sender.tag]
        // One click per physical tap, independent of arrow auto-repeat.
        if keyClicksEnabled { KeyClicks.shared.play(.navigation) }
        let bits = pendingModifiers
        keyRepeatTask?.cancel()
        keyRepeatTask = nil
        tapKey(entry.key)
        guard entry.repeats, let routeID = inputManager?.routeID else { return }
        keyRepeatTask = Task { @MainActor [weak self] in
            // The previous timer armed after 400 ms and fired 70 ms later.
            do {
                try await Task.sleep(for: .milliseconds(470))
                while !Task.isCancelled, self?.inputManager?.routeID == routeID {
                    self?.tapKey(entry.key, repeating: bits)
                    try await Task.sleep(for: .milliseconds(70))
                }
            } catch { return } // Released or interrupted during the delay.
        }
    }

    @objc private func keyBarUp(_ sender: UIButton) {
        keyRepeatTask?.cancel()
        keyRepeatTask = nil
    }

    private func tapKey(_ key: String, repeating: UInt16? = nil) {
        let bits = repeating ?? pendingModifiers
        if repeating == nil && bits != 0 { pendingModifiers = 0 }
        inputManager?.keyDown(key, modifiers: bits)
        inputManager?.keyUp(key, modifiers: bits)
    }

    public override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        stopMomentum()
        for press in presses {
            if let key = press.key, let name = Self.uiKeyToName(key), let route = TouchInputRoute(inputManager) {
                // Carry the chord modifiers (1=Shift 2=Ctrl 4=Alt
                // 8=Cmd) so the host stamps the right CGEventFlags —
                // ⌘C from a Magic Keyboard works end-to-end now.
                let bits = Self.modifierBits(key.modifierFlags)
                heldKeys[key.keyCode] = (route, name, bits)
                inputManager?.keyDown(name, modifiers: bits, typed: key.characters)
            }
        }
        // Don't call super — we consume the events.
    }

    public override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses {
            if let code = press.key?.keyCode, let held = heldKeys.removeValue(forKey: code) {
                held.route.releaseKey(held.name, modifiers: held.bits)
            }
        }
    }

    public override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        resetKeyboardState()
    }

    // MARK: - Coordinate mapping

    private var viewport: TouchViewport {
        TouchViewport(bounds: bounds, canvas: canvasSize, zoom: viewportScale, offset: viewportOffset)
    }

    private func mapToCanvas(_ point: CGPoint) -> CGPoint {
        clampToCanvas(viewport.canvasPoint(point))
    }

    private func clampToCanvas(_ pos: CGPoint) -> CGPoint {
        guard viewport.valid else { return pos }
        return CGPoint(x: max(0, min(canvasSize.width - 1, pos.x)),
                       y: max(0, min(canvasSize.height - 1, pos.y)))
    }

    private func sendMove(_ pos: CGPoint) {
        inputManager?.mouseMove(x: Int32(pos.x), y: Int32(pos.y))
    }

    // MARK: - UIKey → key name

    static func uiKeyToName(_ key: UIKey) -> String? {
        switch key.keyCode {
        case .keyboardReturnOrEnter: return "Enter"
        case .keyboardTab: return "Tab"
        case .keyboardDeleteOrBackspace: return "Backspace"
        case .keyboardDeleteForward: return "Delete"
        case .keyboardEscape: return "Escape"
        case .keyboardLeftArrow: return "ArrowLeft"
        case .keyboardRightArrow: return "ArrowRight"
        case .keyboardUpArrow: return "ArrowUp"
        case .keyboardDownArrow: return "ArrowDown"
        case .keyboardHome: return "Home"
        case .keyboardEnd: return "End"
        case .keyboardPageUp: return "PageUp"
        case .keyboardPageDown: return "PageDown"
        case .keyboardLeftShift, .keyboardRightShift: return "Shift"
        case .keyboardLeftControl, .keyboardRightControl: return "Control"
        case .keyboardLeftAlt, .keyboardRightAlt: return "Alt"
        case .keyboardLeftGUI, .keyboardRightGUI: return "Meta"
        case .keyboardF1: return "F1"
        case .keyboardF2: return "F2"
        case .keyboardF3: return "F3"
        case .keyboardF4: return "F4"
        case .keyboardF5: return "F5"
        case .keyboardF6: return "F6"
        case .keyboardF7: return "F7"
        case .keyboardF8: return "F8"
        case .keyboardF9: return "F9"
        case .keyboardF10: return "F10"
        case .keyboardF11: return "F11"
        case .keyboardF12: return "F12"
        case .keyboardSpacebar: return " "
        default:
            // For printable characters, use the character string.
            let chars = key.charactersIgnoringModifiers
            if chars.count == 1 { return chars }
            return nil
        }
    }
}

#endif
