// StreamSettingsView.swift — viewer-side stream quality controls.
//
// A gear Menu in the StreamView top bar that sends SetStreamSettings
// to the host. Bitrate applies live (it moves the host's adaptive-
// bitrate ceiling); resolution and frame rate restart the host's
// capture pipeline, which interrupts the stream for ~0.5 s.
//
// Selections persist (@AppStorage) and are re-applied automatically on
// connect once the user has customized anything, so "my iPad prefers
// 2.5K @ 60" survives app restarts and host switches.

import SwiftUI
#if os(iOS)
import UIKit
#endif

public struct StreamSettingsView: View {
    /// Sends a SetStreamSettings control message to the host.
    public var onApply: (_ fps: UInt32, _ bitrateKbps: UInt32, _ maxDimension: UInt32) -> Void
    private let onPracticeChange: (Bool) -> Void

    #if os(iOS)
    @State private var practicing = false
    @AppStorage("watch.controls") private var watchControls = false
    /// Set by the session. The trial section hides itself for everyone else.
    var priority: StreamPriorityControl?
    #endif

    // Lightweight defaults: 1080p / 30 fps / 5 Mbps favors latency and
    // battery; users can dial quality up from the gear menu. The viewer
    // is authoritative — these are applied to the host on every connect.
    @AppStorage("stream.maxDimension") private var maxDimension: Int = 1920
    @AppStorage("stream.fps") private var fps: Int = 30
    @AppStorage("stream.bitrateKbps") private var bitrateKbps: Int = 5_000

    public init(
        onPracticeChange: @escaping (Bool) -> Void = { _ in },
        onApply: @escaping (_ fps: UInt32, _ bitrateKbps: UInt32, _ maxDimension: UInt32) -> Void
    ) {
        self.onPracticeChange = onPracticeChange
        self.onApply = onApply
    }

    private static let resolutionOptions: [(label: String, value: Int)] = [
        ("720p-class (1280)", 1280),
        ("1080p-class (1920)", 1920),
        ("2.5K (2560)", 2560),
        ("4K (3840)", 3840),
        (String(localized: "Native"), 0),
    ]
    private static let fpsOptions = [20, 30, 60, 120]
    private static let bitrateOptions: [(label: String, kbps: Int)] = [
        ("2 Mbps", 2_000),
        ("3 Mbps", 3_000),
        ("5 Mbps", 5_000),
        ("10 Mbps", 10_000),
        ("20 Mbps", 20_000),
        ("30 Mbps", 30_000),
    ]

    public var body: some View {
        Menu {
            #if os(iOS)
            Toggle(isOn: $watchControls) {
                Label("Allow Apple Watch controls", systemImage: "applewatch")
            }
            Button {
                practicing = true
            } label: {
                Label("Practice gestures", systemImage: "hand.tap")
            }
            #endif
            #if os(iOS)
            if let priority { StreamPrioritySection(control: priority) }
            #endif
            Section("Resolution") {
                ForEach(Self.resolutionOptions, id: \.value) { option in
                    Button {
                        maxDimension = option.value
                        apply()
                    } label: {
                        HStack {
                            Text(option.label)
                            if maxDimension == option.value {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
            Section("Frame rate") {
                ForEach(Self.fpsOptions, id: \.self) { option in
                    Button {
                        fps = option
                        apply()
                    } label: {
                        HStack {
                            Text("\(option) fps")
                            if fps == option {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
            Section("Max bitrate") {
                ForEach(Self.bitrateOptions, id: \.kbps) { option in
                    Button {
                        bitrateKbps = option.kbps
                        apply()
                    } label: {
                        HStack {
                            Text(option.label)
                            if bitrateKbps == option.kbps {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
        } label: {
            #if os(iOS)
            Image(systemName: "gearshape").font(.caption).foregroundStyle(.white)
            #else
            Image(systemName: "gearshape")
                .font(.caption)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
                .foregroundStyle(.white.opacity(0.85))
            #endif
        }
        #if os(iOS)
        .menuStyle(.button)
        .buttonStyle(GlassButtonStyle())
        #else
        .menuStyle(.borderlessButton)
        #endif
        .accessibilityLabel("Settings")
        #if os(iOS)
        .sheet(isPresented: $practicing) {
            GesturePractice()
        }
        .onChange(of: practicing) { _, open in onPracticeChange(open) }
        #endif
        // No auto-assert on connect: the host is the source of truth for
        // the active settings, which the viewer adopts from the Welcome
        // (two-way settings). Picking an option here still applies it.
    }

    private func apply() {
        onApply(UInt32(fps), UInt32(bitrateKbps), UInt32(maxDimension))
    }
}

#if os(iOS)
struct GesturePractice: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var heightClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var trackpad = UserDefaults.standard.bool(forKey: "input.trackpadMode")
    @State private var lesson = Lesson.click
    @State private var passed = false
    @State private var hint: String?
    @State private var pointer: CGPoint?
    @State private var item: CGPoint?
    @State private var holding = false
    @State private var scroll: CGFloat = 0
    @State private var attempt = 0

    private enum Lesson: Int, CaseIterable {
        case click, drag, secondary, scroll

        var title: String {
            switch self {
            case .click: String(localized: "Click")
            case .drag: String(localized: "Drag and drop")
            case .secondary: String(localized: "Right-click")
            case .scroll: String(localized: "Scroll")
            }
        }

        func instructions(trackpad: Bool) -> String {
            switch self {
            case .click:
                trackpad
                    ? String(localized: "Slide one finger to aim at the star. Lift, then tap anywhere.")
                    : String(localized: "Tap the star with one finger.")
            case .drag:
                trackpad
                    ? String(localized: "The pointer starts on the folder. Tap once, then immediately touch again and slide to the ring. Lift to drop.")
                    : String(localized: "Touch the folder and slide it into the ring. Lift to drop.")
            case .secondary:
                trackpad
                    ? String(localized: "With the pointer on the folder, tap anywhere with two fingers.")
                    : String(localized: "Tap with two fingers, one on each side of the folder.")
            case .scroll:
                String(localized: "Slide two fingers up together until the flag reaches the line.")
            }
        }
    }

    var body: some View {
        NavigationStack {
            let layout = heightClass == .compact
                ? AnyLayout(HStackLayout(spacing: 20))
                : AnyLayout(VStackLayout(spacing: 16))
            layout {
                board
                ScrollView {
                    controls
                }
                .frame(maxHeight: heightClass == .compact ? .infinity : 340)
            }
            .frame(maxWidth: 820, maxHeight: 840)
            .padding()
            .navigationTitle("Practice gestures")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private var controls: some View {
        let stacked = dynamicTypeSize.isAccessibilitySize
        let row = stacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout())
        return VStack(alignment: .leading, spacing: 14) {
            Picker("Practice mode", selection: $trackpad) {
                Text("Touch").tag(false)
                Text("Trackpad").tag(true)
            }
            .pickerStyle(.segmented)
            .onChange(of: trackpad) { reset() }

            row {
                Text(lesson.title).font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                if !stacked { Spacer() }
                Text("\(lesson.rawValue + 1) of \(Lesson.allCases.count)")
                    .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            }
            ProgressView(value: Double(lesson.rawValue + (passed ? 1 : 0)),
                         total: Double(Lesson.allCases.count))
            if passed {
                Label(lesson == .scroll ? "Practice complete" : "Got it!", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green).font(.headline)
            } else {
                Text(hint ?? lesson.instructions(trackpad: trackpad))
                    .fixedSize(horizontal: false, vertical: true)
            }
            row {
                Button { reset() } label: {
                    Image(systemName: "arrow.counterclockwise")
                }
                .accessibilityLabel("Retry gesture")
                Button("Back") { advance(-1) }.disabled(lesson == .click)
                if !stacked { Spacer() }
                Button(lesson == .scroll ? "Start over" : (passed ? "Next" : "Skip")) {
                    advance(1)
                }
                .buttonStyle(.borderedProminent)
            }
            .controlSize(.large)
            .buttonStyle(.bordered)
            Label("Practice stays on this device.", systemImage: "iphone")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func advance(_ step: Int) {
        lesson = Lesson(rawValue: lesson.rawValue + step) ?? .click
        reset()
    }

    private func reset() {
        attempt += 1
        pointer = nil
        item = nil
        holding = false
        scroll = 0
        passed = false
        hint = nil
    }

    private var board: some View {
        GeometryReader { geo in
            let size = geo.size
            let start = CGPoint(x: size.width * 0.24, y: size.height * 0.58)
            let goal = CGPoint(x: size.width * 0.74, y: size.height * 0.4)
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let initial = lesson == .secondary ? center : start
            ZStack {
                LinearGradient(colors: [Color(red: 0.09, green: 0.14, blue: 0.24),
                                        Color(red: 0.08, green: 0.24, blue: 0.30)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Canvas { context, bounds in
                    for x in stride(from: CGFloat(10), to: bounds.width, by: 20) {
                        for y in stride(from: CGFloat(10), to: bounds.height, by: 20) {
                            context.fill(Path(ellipseIn: CGRect(x: x, y: y, width: 2, height: 2)),
                                         with: .color(.white.opacity(0.16)))
                        }
                    }
                }
                if lesson == .scroll {
                    Rectangle().fill(.mint).frame(height: 2)
                        .position(x: center.x, y: size.height * 0.25)
                    badge("flag.fill").position(x: center.x, y: size.height * (0.75 - scroll / 2))
                } else {
                    if lesson == .drag {
                        Circle().strokeBorder(.mint, style: StrokeStyle(lineWidth: 3, dash: [6, 5]))
                            .frame(width: 84, height: 84).position(goal)
                    }
                    badge(lesson == .click ? "star.fill" : "folder.fill")
                        .scaleEffect(holding ? 1.12 : 1)
                        .position(lesson == .drag ? (item ?? start) : (lesson == .click ? goal : center))
                }
                if !passed && lesson != .scroll && (trackpad || pointer != nil) {
                    Image(systemName: "cursorarrow")
                        .font(.title2.bold()).foregroundStyle(.white)
                        .shadow(color: .black, radius: 2)
                        .offset(x: 7, y: 10).position(pointer ?? initial)
                }
                PracticePad(trackpad: trackpad) { event in
                    guard !passed else { return }
                    let current = pointer ?? initial
                    func near(_ p: CGPoint, _ q: CGPoint) -> Bool {
                        hypot(p.x - q.x, p.y - q.y) <= 42
                    }
                    switch event {
                    case .beginDrag:
                        holding = lesson == .drag && near(current, item ?? start)
                    case .move(let point):
                        hint = nil
                        let next = trackpad ? CGPoint(
                            x: min(size.width, max(0, current.x + point.x * 1.6)),
                            y: min(size.height, max(0, current.y + point.y * 1.6))
                        ) : point
                        pointer = next
                        if holding { item = next }
                    case .down(let point):
                        pointer = point
                        holding = lesson == .drag && near(point, item ?? start)
                    case .lift(let tap):
                        if holding {
                            passed = near(current, goal)
                            item = passed ? goal : start
                            if !passed { pointer = nil }
                            holding = false
                        } else if tap && lesson == .click {
                            passed = near(current, goal)
                            if !passed {
                                hint = trackpad
                                    ? String(localized: "Slide the pointer onto the star before tapping.")
                                    : String(localized: "Try tapping closer to the star.")
                            }
                        }
                    case .secondary(let point):
                        if !trackpad { pointer = point }
                        passed = lesson == .secondary && near(trackpad ? current : point, center)
                        if lesson == .secondary && !passed {
                            hint = String(localized: "Center the two-finger click on the folder.")
                        }
                    case .scroll(let dy):
                        if lesson == .scroll {
                            scroll = min(1, max(0, scroll - dy / max(1, size.height / 2)))
                            passed = scroll >= 1
                        }
                    case .cancel:
                        if holding { item = nil }
                        holding = false
                    }
                }
                .id(attempt)
            }
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        }
        .onChange(of: heightClass) { reset() }
    }

    private func badge(_ icon: String) -> some View {
        Image(systemName: passed ? "checkmark" : icon)
            .font(.title.bold()).foregroundStyle(.black)
            .frame(width: 62, height: 62)
            .background(passed ? Color.green : Color.mint, in: Circle())
            .shadow(color: .black.opacity(0.25), radius: 8, y: 4)
    }
}

// A separate touch surface with no connection to the live input manager.
private struct PracticePad: UIViewRepresentable {
    enum Event {
        case down(CGPoint), beginDrag, move(CGPoint), lift(Bool), secondary(CGPoint), scroll(CGFloat), cancel
    }

    let trackpad: Bool
    let send: (Event) -> Void

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.isMultipleTouchEnabled = true
        let tap = UITapGestureRecognizer(target: view, action: #selector(Surface.secondary(_:)))
        tap.numberOfTouchesRequired = 2
        let pan = UIPanGestureRecognizer(target: view, action: #selector(Surface.scroll(_:)))
        pan.minimumNumberOfTouches = 2
        pan.maximumNumberOfTouches = 2
        view.addGestureRecognizer(tap)
        view.addGestureRecognizer(pan)
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {
        view.trackpad = trackpad
        view.send = send
    }

    final class Surface: UIView {
        var trackpad = false
        var send: (Event) -> Void = { _ in }
        private var origin: CGPoint?
        private var previous = CGPoint.zero
        private var moved = false
        private var lastTap: TimeInterval?
        private var dragging = false

        @objc func secondary(_ tap: UITapGestureRecognizer) {
            send(.secondary(tap.location(in: self)))
        }

        @objc func scroll(_ pan: UIPanGestureRecognizer) {
            send(.scroll(pan.translation(in: self).y))
            pan.setTranslation(.zero, in: self)
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard event?.touches(for: self)?.count == 1, let touch = touches.first else {
                cancelContact()
                return
            }
            previous = touch.location(in: self)
            origin = previous
            moved = false
            // Match the live trackpad's tap-and-a-half window.
            dragging = !trackpad || lastTap.map { touch.timestamp - $0 < 0.35 } == true
            lastTap = nil
            if !trackpad { send(.down(previous)) }
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let origin, let touch = touches.first else { return }
            let point = touch.location(in: self)
            defer { previous = point }
            guard moved || hypot(point.x - origin.x, point.y - origin.y) >= (trackpad ? 6 : 8) else { return }
            if !moved && trackpad && dragging { send(.beginDrag) }
            moved = true
            let delta = CGPoint(x: point.x - previous.x, y: point.y - previous.y)
            send(.move(trackpad ? delta : point))
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard origin != nil else { return }
            if !moved { lastTap = touches.first?.timestamp }
            origin = nil
            send(.lift(!moved))
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            cancelContact()
        }

        private func cancelContact() {
            origin = nil
            lastTap = nil
            send(.cancel)
        }
    }
}
#endif
