import CoreGraphics
import Foundation

/// The scroll strip with the Right-click button below it, centered as a group
/// beside one edge. The strip gives way first, so that short pictures keep the
/// corner controls clear; when even 100 pt does not fit, neither is shown.
struct ThumbControlGeometry: Equatable {
    static let width: CGFloat = 44
    static let inset: CGFloat = 24
    private static let gap: CGFloat = 8
    private static let corner: CGFloat = 52

    let strip: CGRect
    let button: CGRect

    init?(pane: CGSize, edge: ThumbEdge) {
        guard edge != .off, pane.width.isFinite, pane.height.isFinite,
              pane.width >= Self.width + 2 * Self.inset else { return nil }
        let fixed = Self.gap + Self.width
        let height = min(220, max(100, pane.height - 2 * Self.corner - fixed)).rounded(.down)
        guard height + fixed + 2 * Self.gap <= pane.height else { return nil }
        let x = edge == .left ? Self.inset : pane.width - Self.inset - Self.width
        let y = ((pane.height - height - fixed) / 2).rounded(.down)
        strip = CGRect(x: x, y: y, width: Self.width, height: height)
        button = CGRect(x: x, y: strip.maxY + Self.gap, width: Self.width, height: Self.width)
    }
}

/// The nudge pad sits in a lower corner and never on the target.
enum NudgePadPlacement {
    static func onLeft(pane: CGSize, pad: CGSize, inset: (left: CGFloat, right: CGFloat), bottom: CGFloat,
                       pointer: CGPoint?, preferred: Bool, current: Bool) -> Bool {
        guard let pointer else { return preferred }
        func covers(_ left: Bool) -> Bool {
            let x = left ? inset.left : pane.width - inset.right - pad.width
            return CGRect(x: x, y: pane.height - bottom - pad.height, width: pad.width, height: pad.height)
                .insetBy(dx: -14, dy: -14).contains(pointer)
        }
        // Stay put until the pointer comes underneath, so the arrows do not
        // jump away from a thumb that is holding one.
        if !covers(current) { return current }
        return covers(!current) ? current : !current
    }
}

#if os(iOS)
import Combine
import SwiftUI
import UIKit

/// What the one-handed controls add to a viewer's input. All of it is armed or
/// held state, so `interrupt()` drops everything at once.
@MainActor
final class InputAssist: ObservableObject {
    let secondary = SecondaryClickArm()
    let nudge = PointerNudge()
    let dragCancel = DragCancel()

    @Published private(set) var dragLocked = false
    @Published private(set) var pointerElsewhere = false
    @Published private(set) var notice: String?
    /// False when the picture is too short for the strip and its button.
    @Published var thumbControlsFit = true
    @Published var trackpadGestures = false

    weak var picture: InputCaptureView?
    private weak var lockedSurface: InputCaptureView?
    private var noticeTimer: Task<Void, Never>?

    init() {
        dragCancel.onPhase = { [weak self] in self?.lockedSurface?.showCancelDrag($0) }
        dragCancel.release = { [weak self] in self?.lockedSurface?.dropLocked() }
        dragCancel.onOutcome = { [weak self] in self?.show($0.message) }
    }

    /// Input stopped or moved to another display.
    func interrupt() {
        nudge.close()
        if secondary.cancel() { Self.announce(String(localized: "Right-click canceled.")) }
    }

    func toggleSecondary() {
        if secondary.cancel() {
            Self.announce(String(localized: "Right-click canceled."))
        } else if !dragLocked, !pointerElsewhere {
            secondary.arm()
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            Self.announce(String(localized: "Right-click armed. Tap the target."))
        }
    }

    func lockChanged(_ active: Bool, on surface: InputCaptureView) {
        if active {
            lockedSurface = surface
            dragLocked = true
            dragCancel.lockEngaged()
        } else if lockedSurface === surface {
            dragCancel.lockEnded()
            lockedSurface = nil
            dragLocked = false
        }
    }

    func drop() { lockedSurface?.dropLocked() }

    func linkedDisplay(_ active: Bool) {
        guard active != pointerElsewhere else { return }
        if active { interrupt() }
        pointerElsewhere = active
    }

    static func announce(_ text: String) {
        UIAccessibility.post(notification: .announcement, argument: text)
    }

    private func show(_ text: String) {
        notice = text
        Self.announce(text)
        noticeTimer?.cancel()
        noticeTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            self?.notice = nil
        }
    }
}

extension DragCancel.Outcome {
    /// Escape was sent. Only the Mac's own picture shows what it did.
    var message: String {
        switch self {
        case .sent: String(localized: "Cancel sent. Check the Mac.")
        case .unsupported: String(localized: "Can’t cancel here. The item is still held.")
        case .notDragging: String(localized: "Nothing was being dragged.")
        case .unanswered: String(localized: "No answer from the Mac. The item may still be held.")
        }
    }
}

private struct InputAssistKey: EnvironmentKey {
    static var defaultValue: InputAssist? { nil }
}

extension EnvironmentValues {
    var inputAssist: InputAssist? {
        get { self[InputAssistKey.self] }
        set { self[InputAssistKey.self] = newValue }
    }
}

extension InputCaptureView {
    func adopt(_ preferences: OneHandPreferences, assist: InputAssist?) {
        spotlightTap = preferences.spotlightTap
        self.assist = assist
        if !constrainTrackpadToCanvas { assist?.picture = self }
    }
}

// MARK: - Picture overlay

struct OneHandOverlay: View {
    let preferences: OneHandPreferences
    let directTouch: Bool
    let size: CGSize
    let canvas: CGSize
    let zoomed: Bool
    let input: InputManager
    let applySettings: (UInt32, UInt32, UInt32) -> Void
    let center: () -> SIMD2<Int32>
    @ObservedObject var assist: InputAssist
    @ObservedObject private var secondary: SecondaryClickArm
    @ObservedObject private var nudge: PointerNudge
    @ObservedObject private var cursor: StreamCursorState
    @State private var padSize = CGSize(width: 164, height: 216)
    @State private var padOnLeft = false

    init(preferences: OneHandPreferences, directTouch: Bool, size: CGSize, canvas: CGSize, zoomed: Bool,
         input: InputManager, assist: InputAssist, cursor: StreamCursorState,
         applySettings: @escaping (UInt32, UInt32, UInt32) -> Void, center: @escaping () -> SIMD2<Int32>) {
        self.preferences = preferences
        self.directTouch = directTouch
        self.size = size
        self.canvas = canvas
        self.zoomed = zoomed
        self.input = input
        self.applySettings = applySettings
        self.center = center
        self.assist = assist
        secondary = assist.secondary
        nudge = assist.nudge
        self.cursor = cursor
    }

    private var geometry: ThumbControlGeometry? {
        assist.pointerElsewhere ? nil : ThumbControlGeometry(pane: size, edge: preferences.thumbEdge)
    }
    private var prefersLeft: Bool { preferences.thumbEdge == .left }
    /// Clear the strip on its edge.
    private var insets: (left: CGFloat, right: CGFloat) {
        let beside = ThumbControlGeometry.inset + ThumbControlGeometry.width + 12
        guard geometry != nil else { return (12, 12) }
        return prefersLeft ? (beside, 12) : (12, beside)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear.allowsHitTesting(false)
            if let geometry { thumbControls(geometry) }
            if preferences.nudge, !assist.pointerElsewhere { nudgeControls }
            if let notice = assist.notice {
                Text(notice)
                    .font(.callout.weight(.medium))
                    .padding(12)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                    .padding(.top, 56).padding(.horizontal, 12)
                    .frame(maxWidth: .infinity)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: size.width, height: size.height)
        .environment(\.colorScheme, .dark)
        .defersSystemGestures(on: geometry == nil ? [] : (prefersLeft ? .leading : .trailing))
        .onChange(of: preferences.thumbEdge == .off || ThumbControlGeometry(pane: size, edge: preferences.thumbEdge) != nil,
                  initial: true) { _, fits in
            assist.thumbControlsFit = fits
        }
        .onChange(of: preferences.thumbEdge) { _, edge in if edge == .off { assist.interrupt() } }
        .onChange(of: preferences.nudge) { _, on in if !on { nudge.close() } }
        .onChange(of: canvas) { assist.interrupt() }
        .onChange(of: nudge.isOpen) { _, open in if open { padOnLeft = placement(current: prefersLeft) } }
        .onChange(of: cursor.position) { if nudge.isOpen { padOnLeft = placement(current: padOnLeft) } }
    }

    private func placement(current: Bool) -> Bool {
        NudgePadPlacement.onLeft(pane: size, pad: padSize, inset: insets, bottom: 12, pointer: cursor.position,
                                 preferred: prefersLeft, current: current)
    }

    @ViewBuilder private func thumbControls(_ geometry: ThumbControlGeometry) -> some View {
        ThumbStrip(assist: assist)
            .frame(width: geometry.strip.width, height: geometry.strip.height)
            .background {
                Capsule().fill(.ultraThinMaterial)
                    .overlay { Capsule().strokeBorder(.white.opacity(0.25)) }
                VStack {
                    Image(systemName: "chevron.up")
                    Spacer()
                    Image(systemName: "chevron.down")
                }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white.opacity(0.75))
                .padding(.vertical, 14)
            }
            .offset(x: geometry.strip.minX, y: geometry.strip.minY)

        Button { assist.toggleSecondary() } label: {
            Image(systemName: "contextualmenu.and.cursorarrow")
                .font(.body.weight(.medium))
                .foregroundStyle(secondary.armed ? Color.black : .white)
                .frame(width: geometry.button.width, height: geometry.button.height)
                .background(secondary.armed ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.ultraThinMaterial),
                            in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(assist.dragLocked)
        .opacity(assist.dragLocked ? 0.45 : 1)
        .accessibilityLabel(secondary.armed ? Text("Tap to right-click") : Text("Right-click"))
        .accessibilityValue(assist.dragLocked ? Text("Drop the item first") : Text(verbatim: ""))
        .accessibilityAddTraits(secondary.armed ? .isSelected : [])
        .offset(x: geometry.button.minX, y: geometry.button.minY)

        if secondary.armed {
            Text("Tap to right-click")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.white)
                .lineLimit(2).minimumScaleFactor(0.7)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(.black.opacity(0.85), in: Capsule())
                .frame(width: max(60, size.width - geometry.button.width - 48), height: geometry.button.height,
                       alignment: prefersLeft ? .leading : .trailing)
                .offset(x: prefersLeft ? geometry.button.maxX + 8 : 16, y: geometry.button.minY)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder private var nudgeControls: some View {
        if nudge.isOpen {
            VStack(alignment: padOnLeft ? .leading : .trailing, spacing: 8) {
                if directTouch {
                    Text("Tap to aim, then press Click.")
                        .font(.footnote.weight(.medium)).foregroundStyle(.white)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(.black.opacity(0.85), in: Capsule())
                        .allowsHitTesting(false)
                }
                NudgePad(nudge: nudge, compact: size.height < 270, dragLocked: assist.dragLocked,
                         drop: assist.drop, applySettings: applySettings)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { padSize = $0 }
            }
            .padding(.leading, insets.left).padding(.trailing, insets.right).padding(.bottom, 12)
            .frame(width: size.width, height: size.height, alignment: padOnLeft ? .bottomLeading : .bottomTrailing)
        } else {
            Button { nudge.open(on: input, center: center()) } label: {
                Label("Nudge", systemImage: "dpad")
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .background(.ultraThinMaterial, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            // The Fit button owns the lower left corner while zoomed.
            .padding(.bottom, prefersLeft && zoomed ? 52 : 8)
            .padding(.horizontal, ThumbControlGeometry.inset)
            .frame(width: size.width, height: size.height, alignment: prefersLeft ? .bottomLeading : .bottomTrailing)
        }
    }
}

// MARK: - Scroll strip

private struct ThumbStrip: UIViewRepresentable {
    let assist: InputAssist

    func makeUIView(context: Context) -> ThumbStripView {
        let view = ThumbStripView()
        view.assist = assist
        return view
    }

    func updateUIView(_ view: ThumbStripView, context: Context) { view.assist = assist }

    static func dismantleUIView(_ view: ThumbStripView, coordinator: ()) { view.cancel() }
}

final class ThumbStripView: UIView {
    weak var assist: InputAssist?
    private var owner: UITouch?
    private var scroll = ThumbScroll()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = true
        accessibilityTraits = .adjustable
        accessibilityLabel = String(localized: "Scroll Mac")
        accessibilityHint = String(localized: "Swipe up for lower rows or down for higher rows.")
    }

    required init?(coder: NSCoder) { fatalError() }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        assist?.picture?.stopThumbGlide()
        guard owner == nil, let touch = touches.first else { return }
        owner = touch
        scroll.begin(at: touch.location(in: self).y, time: touch.timestamp)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let owner, touches.contains(owner) else { return }
        follow(owner)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let owner, touches.contains(owner) else { return }
        follow(owner)
        let scrolled = scroll.scrolling
        let velocity = scroll.end(at: owner.timestamp)
        self.owner = nil
        if scrolled { assist?.picture?.thumbScroll(0, phase: .ended, velocity: velocity) }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let owner, touches.contains(owner) { cancel() }
    }

    func cancel() {
        guard owner != nil else { return }
        owner = nil
        scroll.cancel()
        assist?.picture?.thumbScroll(0, phase: .cancelled)
    }

    private func follow(_ touch: UITouch) {
        guard let step = scroll.move(to: touch.location(in: self).y, time: touch.timestamp) else { return }
        assist?.picture?.thumbScroll(step.dy, phase: step.first ? .began : .changed)
    }

    // About five rows a step. The next value is further down the page.
    override func accessibilityIncrement() { page(-120) }
    override func accessibilityDecrement() { page(120) }

    private func page(_ distance: CGFloat) {
        assist?.picture?.thumbScroll(distance, phase: .began)
        assist?.picture?.thumbScroll(0, phase: .ended)
    }
}

// MARK: - Nudge pad

private struct NudgePad: View {
    @ObservedObject var nudge: PointerNudge
    let compact: Bool
    let dragLocked: Bool
    let drop: () -> Void
    let applySettings: (UInt32, UInt32, UInt32) -> Void

    var body: some View {
        VStack(spacing: 8) {
            if nudge.availability != .ready { explanation }
            if compact {
                HStack(spacing: 4) {
                    ForEach([PointerNudge.Direction.left, .up, .down, .right], id: \.self, content: arrow)
                    click
                    done
                }
            } else {
                Grid(horizontalSpacing: 4, verticalSpacing: 4) {
                    GridRow { gap; arrow(.up); gap }
                    GridRow { arrow(.left); gap; arrow(.right) }
                    GridRow { gap; arrow(.down); gap }
                }
                HStack(spacing: 8) { click; done }
            }
        }
        .padding(8)
        .frame(maxWidth: compact ? nil : 220)
        .fixedSize(horizontal: compact, vertical: true)
        .foregroundStyle(.white)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
        .accessibilityElement(children: .contain)
    }

    private var gap: some View { Color.clear.frame(width: 44, height: 44) }

    private func arrow(_ direction: PointerNudge.Direction) -> some View {
        NudgeArrow(direction: direction, nudge: nudge, enabled: nudge.availability == .ready)
            .frame(width: 44, height: 44)
    }

    private var click: some View {
        Button { if dragLocked { drop() } else { nudge.click() } } label: {
            Text(dragLocked ? "Drop" : "Click")
                .font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.6)
                .padding(.horizontal, 10)
                .frame(minWidth: 64, minHeight: 44)
                .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }

    private var done: some View {
        Button { nudge.close() } label: {
            Text("Done")
                .font(.subheadline.weight(.medium)).lineLimit(1).minimumScaleFactor(0.6)
                .padding(.horizontal, 10)
                .frame(minWidth: 64, minHeight: 44)
                .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Close nudge")
    }

    private var explanation: some View {
        HStack(spacing: 6) {
            Text(nudge.availability == .tooSmall
                 ? "This picture is too small for one-point steps. Raise the resolution."
                 : "The Mac didn’t report its display scale.")
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
            if nudge.availability == .tooSmall {
                StreamSettingsView(onApply: applySettings).frame(minWidth: 44, minHeight: 44)
            }
        }
        .frame(maxWidth: 240)
    }
}

/// UIKit reports the press itself, which a SwiftUI button does not.
private struct NudgeArrow: UIViewRepresentable {
    let direction: PointerNudge.Direction
    let nudge: PointerNudge
    let enabled: Bool

    func makeUIView(context: Context) -> NudgeArrowButton { NudgeArrowButton(direction, nudge: nudge) }

    func updateUIView(_ view: NudgeArrowButton, context: Context) {
        view.isEnabled = enabled
        if !enabled { nudge.endRepeat() }
    }

    static func dismantleUIView(_ view: NudgeArrowButton, coordinator: ()) { view.up() }
}

final class NudgeArrowButton: UIButton {
    private let direction: PointerNudge.Direction
    private weak var nudge: PointerNudge?

    init(_ direction: PointerNudge.Direction, nudge: PointerNudge) {
        self.direction = direction
        self.nudge = nudge
        super.init(frame: .zero)
        var style = UIButton.Configuration.gray()
        let symbol: String
        switch direction {
        case .up: (symbol, accessibilityLabel) = ("arrow.up", String(localized: "Move up one point"))
        case .down: (symbol, accessibilityLabel) = ("arrow.down", String(localized: "Move down one point"))
        case .left: (symbol, accessibilityLabel) = ("arrow.left", String(localized: "Move left one point"))
        case .right: (symbol, accessibilityLabel) = ("arrow.right", String(localized: "Move right one point"))
        }
        style.image = UIImage(systemName: symbol)
        style.baseForegroundColor = .white
        style.contentInsets = .zero
        configuration = style
        addTarget(self, action: #selector(down), for: .touchDown)
        addTarget(self, action: #selector(up), for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit])
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func down() { nudge?.press(direction) }
    @objc func up() { nudge?.endRepeat() }

    /// One activation is one point, never a repeat.
    override func accessibilityActivate() -> Bool {
        guard isEnabled else { return false }
        nudge?.step(direction)
        return true
    }
}

// MARK: - Settings

struct OneHandSettings: View {
    @Binding var preferences: OneHandPreferences
    let trackpadSurface: Bool
    let assist: InputAssist?

    var body: some View {
        Section {
            Picker("Thumb controls", selection: $preferences.thumbEdge) {
                Text("Off").tag(ThumbEdge.off)
                Text("Left edge").tag(ThumbEdge.left)
                Text("Right edge").tag(ThumbEdge.right)
            }
            if preferences.thumbEdge != .off, assist?.thumbControlsFit == false {
                Text("Not enough room").font(.footnote).foregroundStyle(.secondary)
            }
            Toggle("Precision nudge", isOn: $preferences.nudge)
        } header: {
            Text("One-handed")
        } footer: {
            Text("Thumb controls add a scroll strip and a Right-click button over the picture. Precision nudge adds arrows that move the pointer one Mac point at a time.")
        }
        Section {
            Toggle("Four-finger tap opens Spotlight", isOn: $preferences.spotlightTap)
            if preferences.spotlightTap, !trackpadSurface || assist?.trackpadGestures == false {
                Text("Works with a trackpad surface").font(.footnote).foregroundStyle(.secondary)
            }
        } footer: {
            Text("Sends Command-Space. If you changed that shortcut on the Mac, it does whatever you assigned.")
        }
        Section {
            Toggle("Cancel Finder drags (trial)", isOn: $preferences.cancelDrags)
        } footer: {
            Text("Adds a Cancel drag button while a Finder item is locked. It needs a paired Mac. Leaving the app or losing the connection still releases the item, which can drop it.")
        }
    }
}
#endif
