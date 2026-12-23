import SwiftUI

/// One lookup at a time: arm a tap or ask about the pointer, then press one of
/// a few controls. The Mac checks the control again before it presses.
@MainActor
final class NearbyControlsPicker: ObservableObject {
    typealias Message = NearbyControlsMessage
    struct List: Equatable {
        let items: [Message.Item]
        let unlisted: Int
        let truncated: Bool
    }
    enum Phase: Equatable {
        case idle, armed, searching, pressing
        case listed(List)
        case note(String)
    }

    /// The owner turned the option on and the paired Mac said so.
    @Published private(set) var offered = false
    @Published private(set) var phase = Phase.idle
    /// Where the last lookup was, so the list can stay out of its way.
    @Published private(set) var target: CGPoint?
    /// Where the found controls and their numbers are, in window coordinates.
    @Published var found: CGRect?

    private var send: ((Message.Request) -> Bool)?
    private var displayID: UInt32 = 0
    private var request: UUID?
    private var timeout: Task<Void, Never>?
    private let patience: Duration
    private let life: Duration

    init(patience: Duration = .seconds(3), life: Duration = .seconds(30)) {
        self.patience = patience
        self.life = life
    }

    func connect(_ send: @escaping (Message.Request) -> Bool) { self.send = send }

    func arm(displayID: UInt32) {
        cancel()
        self.displayID = displayID
        phase = .armed
        ViewerSpeech.announce(String(localized: "Tap near the control you want."))
    }

    /// `point` is a fraction of the display. The tap is used up by the lookup.
    func tap(_ point: CGPoint) {
        guard phase == .armed, (0...1).contains(point.x), (0...1).contains(point.y) else { return }
        find(point)
    }

    func listNearPointer(displayID: UInt32) {
        cancel()
        self.displayID = displayID
        find(nil)
    }

    private func find(_ point: CGPoint?) {
        let id = UUID()
        target = point
        phase = .searching
        ask(.find(id: id, displayID: displayID, x: point.map { Double($0.x) }, y: point.map { Double($0.y) }), id,
            failure: String(localized: "Controls here can’t be listed. Use the trackpad to aim."))
    }

    func press(_ item: Message.Item) {
        guard case .listed(let list) = phase, list.items.contains(item) else { return }
        let id = UUID()
        phase = .pressing
        ask(.press(id: id, token: item.token), id,
            failure: String(localized: "The Mac didn’t confirm the press. Check the picture."))
    }

    func cancel() {
        timeout?.cancel()
        request = nil
        target = nil
        found = nil
        phase = .idle
    }

    private func ask(_ message: Message.Request, _ id: UUID, failure: String) {
        request = id
        guard send?(message) == true else { return show(failure) }
        after(patience) { [weak self] in
            guard let self, self.request == id else { return }
            self.show(failure)
        }
    }

    private func after(_ delay: Duration, _ work: @escaping () -> Void) {
        timeout?.cancel()
        timeout = Task {
            do { try await Task.sleep(for: delay) } catch { return }
            work()
        }
    }

    private func show(_ text: String) {
        timeout?.cancel()
        request = nil
        phase = .note(text)
        ViewerSpeech.announce(text)
    }

    /// Nil when the attachment to the Mac ended.
    func receive(_ payload: Data?) {
        guard let payload else {
            offered = false
            cancel()
            return
        }
        guard let reply = try? JSONDecoder().decode(Message.Reply.self, from: payload) else { return }
        switch reply {
        case .offered(let on):
            offered = on
            if !on { cancel() }
        case .found(let id, let items, let unlisted, let truncated):
            guard id == request else { return }
            request = nil
            phase = .listed(List(items: Array(items.prefix(Message.maximumItems)), unlisted: unlisted,
                                 truncated: truncated))
            let count = min(items.count, Message.maximumItems)
            ViewerSpeech.announce(count == 0 ? String(localized: "No named controls found here.")
                                             : String(localized: "Controls found: \(count)"))
            // The Mac forgets its side after the same time.
            after(life) { [weak self] in
                guard let self, case .listed = self.phase else { return }
                self.show(String(localized: "That list is out of date. Look again."))
            }
        case .unavailable(let id):
            guard id == request else { return }
            show(String(localized: "Controls here can’t be listed. Use the trackpad to aim."))
        case .pointerElsewhere(let id):
            guard id == request else { return }
            show(String(localized: "The Mac’s pointer isn’t on this display."))
        case .pressed(let id, let outcome):
            guard id == request else { return }
            switch outcome {
            case .done:
                ViewerSpeech.announce(String(localized: "Pressed."))
                cancel()
            case .changed: show(String(localized: "That control changed. Look again."))
            case .expired: show(String(localized: "That list is out of date. Look again."))
            case .unavailable: show(String(localized: "Controls here can’t be listed. Use the trackpad to aim."))
            case .unconfirmed: show(String(localized: "The Mac didn’t confirm the press. Check the picture."))
            }
        }
    }
}

enum NearbyBadges {
    static let size: CGFloat = 34
    /// Far enough apart for a finger to hit the right number.
    static let spacing: CGFloat = 44

    /// A centre for each number: beside its control, inside the picture and
    /// clear of the other numbers and controls where there is room.
    static func centers(for controls: [CGRect], in bounds: CGRect) -> [CGPoint] {
        let area = bounds.insetBy(dx: size / 2 + 2, dy: size / 2 + 2)
        guard !area.isNull, area.width > 0, area.height > 0 else { return controls.map { _ in bounds.origin } }
        var placed: [CGPoint] = []
        for control in controls {
            var best: (point: CGPoint, cost: CGFloat)?
            func consider(_ x: CGFloat, _ y: CGFloat) {
                let point = CGPoint(x: min(area.maxX, max(area.minX, x)), y: min(area.maxY, max(area.minY, y)))
                let badge = CGRect(x: point.x - size / 2, y: point.y - size / 2, width: size, height: size)
                let crowding = placed.reduce(CGFloat.zero) { $0 + max(0, spacing - hypot($1.x - point.x, $1.y - point.y)) }
                let covering = controls.reduce(CGFloat.zero) { sum, other in
                    let overlap = other.intersection(badge)
                    return overlap.isNull ? sum : sum + min(size, overlap.width) * min(size, overlap.height) / size
                }
                let cost = crowding * 100 + covering + hypot(point.x - control.midX, point.y - control.midY)
                if cost < best?.cost ?? .infinity { best = (point, cost) }
            }
            let gap = size / 2 + 6
            consider(control.midX, control.maxY + gap)
            consider(control.midX, control.minY - gap)
            consider(control.maxX + gap, control.midY)
            consider(control.minX - gap, control.midY)
            for ring in 1...6 {
                for step in 0..<12 {
                    let angle = CGFloat(step) * .pi / 6
                    let radius = CGFloat(ring) * spacing
                    consider(control.midX + cos(angle) * radius, control.midY + sin(angle) * radius)
                }
            }
            placed.append(best?.point ?? CGPoint(x: area.midX, y: area.midY))
        }
        return placed
    }
}

extension NearbyControlsMessage.Kind {
    var label: String {
        switch self {
        case .button: String(localized: "button")
        case .checkbox: String(localized: "checkbox")
        case .radio: String(localized: "radio button")
        case .popUp: String(localized: "pop-up menu")
        case .menuButton: String(localized: "menu button")
        case .link: String(localized: "link")
        case .tab: String(localized: "tab")
        }
    }
}

#if os(iOS)
extension NearbyControlsPicker {
    func connect(_ companion: ViewerCompanion) {
        connect { [weak companion] in companion?.send($0, to: Message.feature, acting: $0.acts) == true }
        companion.onFeature(Message.feature) { [weak self] in self?.receive($0) }
    }
}

/// Covers the picture during a lookup. A tap that misses a number must not
/// reach the Mac as a click.
struct NearbyControlsLayer: View {
    @ObservedObject var picker: NearbyControlsPicker
    let viewport: TouchViewport
    let displayID: UInt32?

    var body: some View {
        if picker.phase != .idle {
            ZStack {
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(SpatialTapGesture().onEnded { value in
                        guard viewport.valid else { return }
                        let point = viewport.canvasPoint(value.location)
                        picker.tap(CGPoint(x: point.x / viewport.canvas.width, y: point.y / viewport.canvas.height))
                    })
                if case .listed(let list) = picker.phase {
                    numbers(list.items)
                    GeometryReader { space in
                        let taken = taken(by: list.items).offsetBy(dx: space.frame(in: .global).minX,
                                                                   dy: space.frame(in: .global).minY)
                        Color.clear.onChange(of: taken, initial: true) { picker.found = list.items.isEmpty ? nil : taken }
                    }
                    .allowsHitTesting(false)
                }
            }
            .clipped()
            // The list says the same with full names.
            .accessibilityHidden(true)
            .onChange(of: displayID) { picker.cancel() }
            .onDisappear { picker.cancel() }
        }
    }

    private func frame(_ item: NearbyControlsMessage.Item) -> CGRect {
        let canvas = viewport.canvas
        let origin = viewport.viewPoint(CGPoint(x: item.x * canvas.width, y: item.y * canvas.height))
        return CGRect(x: origin.x, y: origin.y, width: item.w * canvas.width * viewport.scale,
                      height: item.h * canvas.height * viewport.scale)
    }

    private func taken(by items: [NearbyControlsMessage.Item]) -> CGRect {
        let frames = items.map(frame), half = NearbyBadges.size / 2
        return NearbyBadges.centers(for: frames, in: viewport.bounds).reduce(frames.reduce(CGRect.null) { $0.union($1) }) {
            $0.union(CGRect(x: $1.x - half, y: $1.y - half, width: half * 2, height: half * 2))
        }
        .intersection(viewport.bounds)
    }

    private func numbers(_ items: [NearbyControlsMessage.Item]) -> some View {
        let frames = items.map(frame)
        let centers = NearbyBadges.centers(for: frames, in: viewport.bounds)
        return ForEach(Array(items.enumerated()), id: \.element.token) { index, item in
            Path { path in
                path.move(to: centers[index])
                path.addLine(to: CGPoint(x: frames[index].midX, y: frames[index].midY))
            }
            .stroke(.yellow, lineWidth: 1.5)
            Path(roundedRect: frames[index].insetBy(dx: -2, dy: -2), cornerRadius: 4)
                .stroke(.yellow, lineWidth: 2)
            Button { picker.press(item) } label: {
                Text(verbatim: "\(index + 1)")
                    .font(.system(size: 19, weight: .bold, design: .rounded))
                    .foregroundStyle(.black)
                    .frame(width: NearbyBadges.size, height: NearbyBadges.size)
                    .background(.yellow, in: Circle())
                    .overlay(Circle().strokeBorder(.black.opacity(0.7), lineWidth: 1))
                    .frame(width: NearbyBadges.spacing, height: NearbyBadges.spacing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .position(centers[index])
        }
    }
}

struct NearbyControlsPanel: View {
    @ObservedObject var picker: NearbyControlsPicker
    let displayID: UInt32?
    /// How tall the panel can be without covering the controls it lists.
    let room: CGFloat
    let aim: () -> Void
    @AccessibilityFocusState private var first: Bool
    @State private var rowsHeight: CGFloat = 0
    @State private var restHeight: CGFloat = 0

    private var listHeight: CGFloat { min(rowsHeight, max(110, min(300, room - restHeight))) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch picker.phase {
            case .idle: EmptyView()
            case .armed: Text("Tap near the control you want.").font(.headline)
            case .searching, .pressing:
                HStack(spacing: 10) {
                    ProgressView()
                    if picker.phase == .pressing { Text("Waiting for the Mac…") } else { Text("Looking for controls…") }
                }
                .font(.headline)
            case .note(let text): Text(text).font(.headline)
            case .listed(let list): listed(list)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { actions }
                VStack(alignment: .leading, spacing: 8) { actions }
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        }
        .padding(16)
        .frame(maxWidth: 460, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
        .keepsTouches()
        .padding(12)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            if case .listed(let list) = picker.phase, !list.items.isEmpty { restHeight = height - listHeight }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAction(.escape, picker.cancel)
    }

    @ViewBuilder private var actions: some View {
        Button("Cancel", action: picker.cancel)
        if case .note = picker.phase, let displayID {
            Button("Look again") { picker.arm(displayID: displayID) }
        }
        Button("Aim precisely") {
            picker.cancel()
            aim()
        }
    }

    @ViewBuilder private func listed(_ list: NearbyControlsPicker.List) -> some View {
        if list.items.isEmpty {
            Text("No named controls found here.").font(.headline)
        } else {
            // Two rows at least, or nobody sees that there is a list.
            ScrollView {
                rows(list.items).onGeometryChange(for: CGFloat.self) { $0.size.height } action: { rowsHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: listHeight)
        }
        if list.unlisted > 0 {
            Text("Controls without a short name, not listed: \(list.unlisted)")
                .font(.footnote).foregroundStyle(.secondary)
        }
        if list.truncated {
            Text("Some controls may be missing.").font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func rows(_ items: [NearbyControlsMessage.Item]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.token) { index, item in
                Button { picker.press(item) } label: {
                    Text(verbatim: "\(index + 1). \(item.name), \(item.kind.label)")
                        .font(.title3.weight(.medium))
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityFocused($first, equals: index == 0)
                if index < items.count - 1 { Divider() }
            }
        }
        .onAppear { first = true }
    }
}

/// Toolbar entries. Each one is absent unless the paired Mac offers it.
/// Equatable for the reason given at SendToMacMenu.
struct MacAccessButton: View, Equatable {
    let item: ViewerToolbarItem
    @ObservedObject var companion: ViewerCompanion
    @ObservedObject var controls: NearbyControlsPicker
    @ObservedObject var selection: SelectionAdjuster
    let displayID: UInt32?
    /// Releases anything held on the Mac before the picture is covered.
    let prepare: () -> Void

    static func == (a: Self, b: Self) -> Bool {
        a.item == b.item && a.displayID == b.displayID && a.companion === b.companion
            && a.controls === b.controls && a.selection === b.selection
    }

    var body: some View {
        if item == .adjustSelection, companion.supports(TextSelectionMessage.feature), companion.status.accessibility,
           companion.status.textFocused || selection.isOpen {
            Button {
                prepare()
                if selection.isOpen { selection.close() } else {
                    controls.cancel()
                    selection.open()
                }
            } label: {
                Image(systemName: "selection.pin.in.out").font(.caption).foregroundStyle(.white.opacity(0.85))
            }
            .buttonStyle(GlassButtonStyle(isActive: selection.isOpen))
            .accessibilityLabel("Adjust selection")
        }
        if item == .nearbyControls, companion.supports(NearbyControlsMessage.feature), companion.status.accessibility, controls.offered {
            Menu {
                // A section footer isn't shown in a menu.
                if displayID == nil { Text("Choose one display first.") }
                Group {
                    Button("Find nearby controls", systemImage: "scope") { start { controls.arm(displayID: $0) } }
                    Button("List controls near the pointer", systemImage: "list.number") {
                        start { controls.listNearPointer(displayID: $0) }
                    }
                }
                .disabled(displayID == nil)
            } label: {
                Image(systemName: "scope").font(.caption).foregroundStyle(.white.opacity(0.85))
            }
            .buttonStyle(GlassButtonStyle(isActive: controls.phase != .idle))
            .accessibilityLabel("Nearby controls")
        }
    }

    private func start(_ work: (UInt32) -> Void) {
        guard let displayID else { return }
        prepare()
        selection.close()
        work(displayID)
    }
}

/// At most one panel. It moves to the top when the lookup was in the lower half
/// of the picture, or when the controls found there leave it no room below.
struct MacAccessPanels: ViewModifier {
    @ObservedObject var controls: NearbyControlsPicker
    @ObservedObject var selection: SelectionAdjuster
    let displayID: UInt32?
    let topInset: CGFloat
    /// False while the Mac isn't confirmed. Nothing here may act on it then.
    let allowed: Bool
    let aim: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func place(in area: CGRect) -> (high: Bool, room: CGFloat) {
        let high = controls.phase != .idle && (controls.target?.y ?? 0) > 0.5
        guard let found = controls.found else { return (high, .infinity) }
        let above = found.minY - area.minY - topInset, below = area.maxY - found.maxY
        let wanted = high ? above : below, other = high ? below : above
        return wanted < 250 && other > wanted ? (!high, other) : (high, wanted)
    }

    func body(content: Content) -> some View {
        content.overlay {
            GeometryReader { space in
                let (high, room) = place(in: space.frame(in: .global))
                Group {
                    if !allowed {
                        EmptyView()
                    } else if controls.phase != .idle {
                        NearbyControlsPanel(picker: controls, displayID: displayID, room: room, aim: aim)
                    } else if selection.isOpen {
                        SelectionPanel(model: selection)
                    }
                }
                .keepsClear()
                .padding(.top, high ? topInset : 0)
                .transition(reduceMotion ? .opacity : .move(edge: high ? .top : .bottom).combined(with: .opacity))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: high ? .top : .bottom)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: controls.phase != .idle || selection.isOpen)
        .onChange(of: allowed) {
            guard !allowed else { return }
            controls.cancel()
            selection.close()
        }
    }
}
#endif
