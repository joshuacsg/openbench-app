import CoreGraphics
import Foundation

/// Keep enough of the desktop visible to act on while typing. On short
/// landscape displays, place controls beside the picture instead.
struct InputDeckGeometry {
    let video: CGSize
    let controlsWidth: CGFloat
    let pad: CGFloat
    let keys: CGFloat
    let sideBySide: Bool
    static let handle: CGFloat = 22
    /// Where the picture and the controls go when a fold divides the view. nil
    /// without a usable division, and with no controls: then the picture stays
    /// whole. No device reports a division to the app yet, see docs/specs/B01.md.
    let split: (picture: CGRect, controls: CGRect)?

    init(size: CGSize, padHeight: CGFloat?, keysHeight: CGFloat?, division: CGRect? = nil) {
        let width = max(0, size.width), height = max(0, size.height)
        let count = (padHeight == nil ? 0 : 1) + (keysHeight == nil ? 0 : 1)
        if count > 0, let split = Self.split(CGSize(width: width, height: height), by: division) {
            self.split = split
            sideBySide = split.controls.minX > 0
            controlsWidth = split.controls.width
            video = split.picture.size
            let room = max(0, split.controls.height - CGFloat(count) * Self.handle)
            let share = min(1, room / max(1, max(0, padHeight ?? 0) + max(0, keysHeight ?? 0)))
            pad = (max(0, padHeight ?? 0) * share).rounded(.down)
            keys = (max(0, keysHeight ?? 0) * share).rounded(.down)
            return
        }
        split = nil
        sideBySide = count > 0 && width > 610 && height < 410
        controlsWidth = sideBySide ? min(510, width * 0.49) : width
        let usable = max(0, (sideBySide ? height : height - min(170, height * 0.4)) - CGFloat(count) * Self.handle)
        let desiredPad = max(0, padHeight ?? 0), desiredKeys = max(0, keysHeight ?? 0)
        let share = min(1, usable / max(1, desiredPad + desiredKeys))
        pad = (desiredPad * share).rounded(.down)
        keys = (desiredKeys * share).rounded(.down)
        video = CGSize(width: sideBySide ? width - controlsWidth - 8 : width,
                       height: sideBySide ? height : max(0, height - pad - keys - CGFloat(count) * Self.handle))
    }

    /// The two sides of a division that crosses the whole view and leaves each
    /// side usable. Picture first, as in the layouts above.
    private static func split(_ size: CGSize, by division: CGRect?) -> (picture: CGRect, controls: CGRect)? {
        let bounds = CGRect(origin: .zero, size: size), smallest: CGFloat = 160
        guard let division, bounds.insetBy(dx: -0.5, dy: -0.5).contains(division) else { return nil }
        if division.height >= size.height - 0.5 {
            guard division.minX >= smallest, size.width - division.maxX >= smallest else { return nil }
            return (CGRect(x: 0, y: 0, width: division.minX, height: size.height),
                    CGRect(x: division.maxX, y: 0, width: size.width - division.maxX, height: size.height))
        }
        guard division.width >= size.width - 0.5,
              division.minY >= smallest, size.height - division.maxY >= smallest else { return nil }
        return (CGRect(x: 0, y: 0, width: size.width, height: division.minY),
                CGRect(x: 0, y: division.maxY, width: size.width, height: size.height - division.maxY))
    }

    /// Room for the picture and its controls. `keyboardTop` is measured from the
    /// top of that room, and `reserve` is taken off the top first.
    static func available(_ size: CGSize, keyboardTop: CGFloat?, reserve: CGFloat = 0) -> CGSize {
        let height = size.height - reserve
        guard let keyboardTop else { return CGSize(width: size.width, height: height) }
        return CGSize(width: size.width, height: min(height, max(70, keyboardTop - reserve - 4)))
    }
}

#if canImport(UIKit)
import SwiftUI

private struct SizeHandle: View {
    let title: LocalizedStringKey
    @Binding var height: CGFloat
    let limits: ClosedRange<CGFloat>
    @State private var start: CGFloat?

    var body: some View {
        Capsule()
            .fill(.white.opacity(start == nil ? 0.3 : 0.75))
            .frame(width: 42, height: 5)
            .frame(maxWidth: .infinity)
            .frame(height: InputDeckGeometry.handle)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { drag in
                    if start == nil { start = height }
                    resize((start ?? height) - drag.translation.height)
                }
                .onEnded { _ in start = nil })
            .accessibilityRepresentation {
                Slider(value: $height, in: limits, step: 5) { Text(title) }
                    .accessibilityValue(Text(verbatim: String(Int(height))))
            }
    }
    private func resize(_ newHeight: CGFloat) {
        height = min(limits.upperBound, max(limits.lowerBound, newHeight))
    }
}

struct ViewerWorkspace<Picture: View>: View {
    @Binding var profile: ViewerProfile
    let showKeys: Bool
    let systemKeyboard: Bool
    let session: StreamSession
    let input: InputManager
    let surfaces: NSHashTable<InputCaptureView>
    let cursor: StreamCursorState
    var macLayout: KeyboardLayoutMap?
    @Binding var scale: CGFloat
    @Binding var offset: CGPoint
    /// Room above the picture that must not shape a temporary Mac display.
    let toolbarReserve: CGFloat
    @Binding var displayArea: CGSize
    let assist: InputAssist
    var displayID: UInt32?
    let companion: ViewerCompanion
    @ViewBuilder let picture: () -> Picture
    @StateObject private var keyboard = DockedKeyboardTracker()

    var body: some View {
        GeometryReader { geometry in
            let available = availableSize(in: geometry)
            let deck = self.deck(in: available)
            let layout = deck.sideBySide ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                picture()
                    .frame(width: deck.video.width, height: deck.video.height)
                    .clipped()
                    .overlay { oneHandControls(video: deck.video) }
                if showKeys || profile.dedicatedPad {
                    VStack(spacing: 0) {
                        if showKeys {
                            SizeHandle(title: "Resize keyboard", height: $profile.keysHeight, limits: 165...420)
                            MacKeyDeck(input: input, clicks: profile.keyClicks,
                                       layout: macLayout.flatMap { $0.fitsDeck ? $0 : nil })
                                .frame(height: deck.keys)
                        }
                        if profile.dedicatedPad {
                            SizeHandle(title: "Resize trackpad", height: $profile.padHeight, limits: 90...500)
                            trackpad(video: deck.video)
                                .frame(height: deck.pad)
                        }
                    }
                    .frame(width: deck.controlsWidth)
                }
            }
            .frame(width: available.width, height: available.height, alignment: .top)
            .onChange(of: self.deck(in: availableSize(in: geometry, reserve: toolbarReserve)).video, initial: true) { _, size in
                displayArea = size
            }
            .environment(\.inputAssist, assist)
            .onAppear { connectNudge(video: deck.video) }
            .onChange(of: deck.video) { connectNudge(video: deck.video) }
        }
        .onChange(of: nudgeSteps, initial: true) { _, steps in assist.nudge.configure(steps) }
        .onChange(of: displayID) {
            assist.interrupt()
            input.forgetPointer()
        }
        .onChange(of: session.canvasSize) { old, new in input.rescalePointer(from: old, to: new) }
        .onChange(of: session.trackpadGestures, initial: true) { _, on in assist.trackpadGestures = on }
        .onChange(of: profile.oneHand.cancelDrags, initial: true) { _, on in connectDragCancel(on) }
        .onDisappear {
            assist.interrupt()
            assist.nudge.onMove = nil // It captures this workspace.
            connectDragCancel(false)
        }
    }

    private func oneHandControls(video: CGSize) -> some View {
        OneHandOverlay(preferences: profile.oneHand, directTouch: !profile.trackpad, size: video,
                       canvas: session.canvasSize, zoomed: scale > 1.01, input: input, assist: assist, cursor: cursor,
                       applySettings: { [weak session] fps, bitrate, dimension in
                           session?.sendControl(.setStreamSettings(fps: fps, bitrateKbps: bitrate,
                                                                   maxDimension: dimension))
                       },
                       center: {
                           let view = viewport(video)
                           let point = view.canvasPoint(CGPoint(x: video.width / 2, y: video.height / 2))
                           return SIMD2(Int32(max(0, point.x)), Int32(max(0, point.y)))
                       })
    }

    private func viewport(_ video: CGSize) -> TouchViewport {
        TouchViewport(bounds: CGRect(origin: .zero, size: video), canvas: session.canvasSize,
                      zoom: scale, offset: offset)
    }

    private var nudgeSteps: [PointStep] {
        let canvas = session.canvasSize
        guard canvas.width > 0, canvas.height > 0 else { return [] }
        return PointStep.steps(
            canvas: .init(id: 0, width: Int(canvas.width), height: Int(canvas.height)),
            layout: session.canvasRegions.map { .init(id: $0.id, x: $0.x, y: $0.y, width: $0.width, height: $0.height) },
            displays: session.availableDisplays.map { .init(id: $0.id, width: $0.width, height: $0.height, scale: $0.scale) },
            active: displayID)
    }

    /// Show the crosshair at the nudged pixel, pan to it while zoomed, and let
    /// the picture and the pad continue from there.
    private func connectNudge(video: CGSize) {
        assist.nudge.onMove = { pixel in
            guard session.canvasSize.width > 0, video.width > 0 else { return }
            let canvas = CGPoint(x: Int(pixel.x), y: Int(pixel.y))
            let view = viewport(video)
            let moved = view.resolve(view.viewPoint(canvas), follow: profile.followPointer)
            if moved.offset != offset { offset = moved.offset }
            for surface in surfaces.allObjects { surface.adoptCursor(canvas: canvas) }
            cursor.position = moved.point
        }
        assist.nudge.onStep = { UISelectionFeedbackGenerator().selectionChanged() }
    }

    private func connectDragCancel(_ on: Bool) {
        let trial = assist.dragCancel
        trial.enabled = on
        trial.send = on ? { [weak companion] request in
            // Asking what is possible changes nothing. Escape does.
            companion?.send(request, to: DragCancelRequest.feature, acting: request.op == .cancel) ?? false
        } : nil
        companion.onFeature(DragCancelRequest.feature, on ? { [weak trial] payload in
            guard let payload else { trial?.linkClosed(); return }
            guard let reply = try? JSONDecoder().decode(DragCancelReply.self, from: payload) else { return }
            trial?.receive(reply)
        } : nil)
    }

    private func deck(in size: CGSize) -> InputDeckGeometry {
        InputDeckGeometry(size: size,
            padHeight: profile.dedicatedPad ? profile.padHeight : nil,
            keysHeight: showKeys ? profile.keysHeight : nil)
    }

    private func availableSize(in geometry: GeometryProxy, reserve: CGFloat = 0) -> CGSize {
        let top = systemKeyboard ? keyboard.dockedTop.map { $0 - geometry.frame(in: .global).minY } : nil
        return InputDeckGeometry.available(geometry.size, keyboardTop: top, reserve: reserve)
    }

    private func trackpad(video: CGSize) -> some View {
        RoundedRectangle(cornerRadius: 18)
            .fill(Color(white: 0.135))
            .overlay {
                RoundedRectangle(cornerRadius: 18).strokeBorder(.white.opacity(0.12))
                Image(systemName: "rectangle.and.hand.point.up.left")
                    .font(.title2).foregroundStyle(.white.opacity(0.28))
                InputCaptureViewRepresentable(inputManager: input, canvasSize: session.canvasSize,
                    profile: profile, surfaces: surfaces, trackpadMode: true,
                    trackpadGestures: session.trackpadGestures, constrainTrackpadToCanvas: true,
                    onCanvasPointerMoved: { pt in
                        guard let pt, session.canvasSize.width > 0, video.width > 0 else { return }
                        let view = viewport(video)
                        let target = view.viewPoint(pt)
                        let moved = view.resolve(target, follow: profile.followPointer)
                        if moved.offset != offset { offset = moved.offset }
                        cursor.position = moved.point
                    })
            }
            .accessibilityLabel("Trackpad")
            .accessibilityHint("Slide to move, tap to click, or use two fingers to scroll.")
    }
}

/// A compact physical-key layout for shortcuts and terminal navigation.
/// The system keyboard remains available for full IME and language support.
struct MacKeyDeck: View {
    let input: InputManager
    let clicks: Bool
    /// The paired Mac's layout. nil shows QWERTY.
    var layout: KeyboardLayoutMap?
    /// Keys never move while a modifier waits for one.
    @State private var shown: KeyboardLayoutMap?
    @State private var modifiers: UInt16 = 0
    @State private var symbols = false

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 3) { row(0, symbols: "1234567890", letters: "qwertyuiop") }
            HStack(spacing: 3) { row(1, symbols: "-/:;()$&@", letters: "asdfghjkl") }
            HStack(spacing: 3) {
                modifier("⇧", "Shift", 1)
                row(2, symbols: ".,?!'[]", letters: "zxcvbnm")
                key("⌫", "Backspace", click: .delete)
            }
            HStack(spacing: 3) {
                key("esc", "Escape")
                key("tab", "Tab")
                modifier("⌃", "Control", 2)
                modifier("⌥", "Option", 4)
                modifier("⌘", "Command", 8)
                key("←", "ArrowLeft")
                key("↓", "ArrowDown")
                key("↑", "ArrowUp")
                key("→", "ArrowRight")
            }
            HStack(spacing: 3) {
                cap(symbols ? "ABC" : "123", active: symbols) { symbols.toggle() }
                cap(shown.map { "space · \($0.name)" } ?? "space", click: .space) { tap("Space") }
                    .accessibilityLabel("Space")
                    .accessibilityValue(Text(verbatim: shown?.name ?? ""))
                key("return", "Enter", click: .enter)
            }
        }
        .font(.system(.callout, design: .rounded, weight: .medium))
        .environment(\.colorScheme, .dark)
        .onChange(of: clicks, initial: true) {
            if clicks { KeyClicks.shared.prepare() }
        }
        .onChange(of: layout, initial: true) { if modifiers == 0 { shown = layout } }
        .onChange(of: modifiers) { if modifiers == 0 { shown = layout } }
    }

    @ViewBuilder private func row(_ index: Int, symbols page: String, letters: String) -> some View {
        if symbols {
            keys(page)
        } else if let shown {
            ForEach(shown.rows[index], id: \.code, content: macKey)
        } else {
            keys(letters)
        }
    }

    /// One of the Mac's own letters. Command can stand for another character,
    /// for example a Latin letter on a Russian Mac.
    private func macKey(_ key: KeyboardLayoutMap.Key) -> some View {
        let label = modifiers & 8 != 0 && key.command.count == 1 ? key.command
            : modifiers & 1 != 0 ? key.capital : key.plain
        return cap(label, letter: true, click: .character(Character(key.plain))) {
            if modifiers & ~1 == 0 {
                if shown?.composes == true {
                    input.keyDown(key.plain, modifiers: modifiers, typed: label)
                    input.keyUp(key.plain, modifiers: modifiers)
                } else { input.textInput(label) }
                modifiers = 0
            } else { tap(modifiers & 8 != 0 ? label : key.plain) }
        }
    }

    private func keys(_ row: String) -> some View {
        ForEach(Array(row), id: \.self) { letter in
            let value = String(letter)
            cap(modifiers & 1 == 1 ? value.uppercased() : value, letter: true, click: .character(letter)) {
                if modifiers == 0 || modifiers == 1 {
                    input.textInput(modifiers == 1 ? value.uppercased() : value)
                    modifiers = 0
                } else { tap(value) }
            }
        }
    }

    private func modifier(_ symbol: String, _ label: LocalizedStringKey, _ mask: UInt16) -> some View {
        cap(symbol, active: modifiers & mask != 0) { modifiers ^= mask }
            .accessibilityLabel(label)
            .accessibilityAddTraits(modifiers & mask == 0 ? [] : .isSelected)
    }

    private func key(_ label: String, _ key: String, click: KeyClick = .navigation) -> some View {
        cap(label, click: click) { tap(key) }.accessibilityLabel(Text(key))
    }

    private func tap(_ key: String) {
        input.keyDown(key, modifiers: modifiers)
        input.keyUp(key, modifiers: modifiers)
        modifiers = 0
    }

    private func cap(_ title: String, active: Bool = false, letter: Bool = false,
                     click: KeyClick = .modifier, action: @escaping () -> Void) -> some View {
        Button {
            if clicks { KeyClicks.shared.play(click) }
            action()
        } label: {
            Text(verbatim: title).lineLimit(1).minimumScaleFactor(0.65)
                .padding(.horizontal, letter ? 0 : 5)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(active ? Color.accentColor : Color(white: letter ? 0.27 : 0.18),
                            in: RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
    }
}
#endif
