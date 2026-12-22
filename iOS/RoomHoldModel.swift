import SwiftUI
import UIKit

/// Runs RoomHold for the monitor's stream: keeps the picture the room was
/// showing, and proves there is a current one before handing the room back.
@MainActor
final class RoomHoldModel: ObservableObject {
    @Published private(set) var state = RoomHold()
    @Published private(set) var picture: CGImage?
    @Published private(set) var notice: String?
    @Published private(set) var busy = false
    /// The preview sheet in Second screen mode. Trackpad mode shows its
    /// preview above the pad instead.
    @Published var showsSheet = false
    @Published private var drewFrame = false

    private let session: StreamSession
    private weak var renderer: MetalRenderer?
    private var resumeCheck: Task<Void, Never>?
    private var memoryWarning: NSObjectProtocol?

    init(session: StreamSession) {
        self.session = session
        memoryWarning = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handle(.imageLost) }
        }
    }

    /// There must be a separate output showing a frame, or nothing to hold.
    var canHold: Bool {
        state.attached && !state.engaged && !busy && drewFrame && renderer != nil && session.videoReady
    }

    func handle(_ event: RoomHold.Event) {
        // A picture still on its way must not start a hold after the session.
        if event == .sessionEnded { busy = false }
        let old = state
        var next = state
        next.handle(event)
        guard next != old else { return }
        state = next
        if !next.hasImage { picture = nil }
        if !next.engaged {
            showsSheet = false
            notice = nil
        }
        if old.resuming && !next.resuming { resumeCheck?.cancel() }
        if next.engaged, old.output == .image, next.output == .black {
            announce(String(localized: "Room display is blank. Preview to resume."))
        }
    }

    // MARK: - Video views

    /// The room mounted a video view. Its first frame ends a confirmed resume.
    func roomRenderer(_ renderer: MetalRenderer) {
        self.renderer = renderer
        renderer.keepsPicture = true
        renderer.onFirstPicture = { [weak self, weak renderer] in
            Task { @MainActor in
                guard let self, let renderer, self.renderer === renderer else { return }
                self.drewFrame = true
                let resumed = self.state.resuming
                self.handle(.drawn)
                if resumed { self.announce(String(localized: "Room display is live.")) }
            }
        }
        // Views are created during an update, so publish on the next turn.
        Task { [weak self] in self?.drewFrame = false }
        if state.resuming { requestFrame() }
    }

    /// A still Mac sends nothing by itself to a new video view.
    func requestFrame() { session.sendControl(.requestKeyframe) }

    // MARK: - Actions

    func hold() {
        guard canHold, let renderer else { return }
        busy = true
        renderer.freeze { [weak self] image in
            Task { @MainActor in self?.froze(image) }
        }
    }

    private func froze(_ image: CGImage?) {
        guard busy else { return }
        busy = false
        picture = image
        handle(.hold(captured: image != nil))
        if !state.hasImage { picture = nil }
        announce(state.hasImage
            ? String(localized: "Room display held") + ". " + String(localized: "Keep FastPort open. Switching apps can change the room display.")
            : String(localized: "Room display is blank. Preview to resume."))
    }

    func preview() {
        notice = nil
        handle(.preview)
    }

    func keepHolding() {
        showsSheet = false
        handle(.keepHolding)
    }

    func showToRoom() {
        // The button only exists inside the preview. A sheet and the pad's
        // preview can swap places, so say again which one is on screen.
        handle(.preview)
        guard state.previewing, !state.resuming, !busy else { return }
        busy = true
        notice = nil
        Task {
            let current = await session.currentPicture() != nil
            busy = false
            guard state.engaged else { return }
            handle(.confirm(current: current))
            guard state.resuming else { return missingPicture() }
            resumeCheck = Task { [weak self] in
                // The room's view asks for a frame when it appears. Ask again
                // once in case that datagram was lost.
                do {
                    try await Task.sleep(for: .milliseconds(800))
                    self?.requestFrame()
                    try await Task.sleep(for: .milliseconds(1200))
                } catch { return }
                guard let self, self.state.resuming else { return }
                self.handle(.resumeTimedOut)
                self.missingPicture()
            }
        }
    }

    private func missingPicture() {
        notice = String(localized: "No current picture yet.")
        announce(notice ?? "")
    }

    private func announce(_ text: String) {
        UIAccessibility.post(notification: .announcement, argument: text)
    }
}

/// On the iPad for as long as the room display is held.
struct RoomHoldBar: View {
    @ObservedObject var controller: ExternalDisplayController
    @ObservedObject var room: RoomHoldModel

    init(controller: ExternalDisplayController) {
        self.controller = controller
        room = controller.room
    }

    private var title: LocalizedStringKey {
        room.state.hasImage ? "Room display held" : "Room display is blank. Preview to resume."
    }

    private var detail: String {
        if let notice = room.notice { return notice }
        if controller.monitorSession.state != .connected { return String(localized: "Reconnecting…") }
        return String(localized: "Keep FastPort open. Switching apps can change the room display.")
    }

    var body: some View {
        if room.state.engaged, controller.isMonitorConnected {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { label; button }
                VStack(alignment: .leading, spacing: 8) { label; button }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .foregroundStyle(.black)
            .background(.orange, in: RoundedRectangle(cornerRadius: 16))
            .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
            .padding(.horizontal, 12)
            .frame(maxWidth: 640)
        }
    }

    private var label: some View {
        HStack(spacing: 10) {
            Image(systemName: "pause.rectangle.fill").font(.title3).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail).font(.caption)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var button: some View {
        // Trackpad mode already shows the preview and its buttons.
        if !controller.inputTargetsMonitor {
            Button("Preview and resume") { room.showsSheet = true }
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.borderedProminent)
                .tint(.black)
                .foregroundStyle(.white)
        }
    }
}

/// The monitor's stream, live on the iPad while the room can't see it.
struct RoomPreview: View {
    @ObservedObject var controller: ExternalDisplayController
    @ObservedObject var room: RoomHoldModel
    /// Above the pad there is no other way back, so nothing to dismiss.
    var abovePad = false

    init(controller: ExternalDisplayController, abovePad: Bool = false) {
        self.controller = controller
        self.abovePad = abovePad
        room = controller.room
    }

    private var session: StreamSession { controller.monitorSession }

    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                Color.black
                if room.state.engaged && !room.state.roomDrawsVideo && session.state == .connected {
                    MetalVideoView(session: session, onRenderer: { _ in room.requestFrame() })
                    if abovePad { MonitorCursorOverlay(controller: controller) }
                } else {
                    ProgressView().tint(.white)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .accessibilityElement()
            .accessibilityLabel("Live preview. The room can’t see this.")
            Text(room.notice ?? String(localized: "The room will see what is live when you tap."))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { buttons }
                VStack(spacing: 8) { buttons }
            }
        }
        .onAppear { room.preview() }
        .onDisappear { room.keepHolding() }
    }

    @ViewBuilder private var buttons: some View {
        if !abovePad {
            Button("Keep holding") { room.keepHolding() }.buttonStyle(.bordered)
        }
        Button { room.showToRoom() } label: {
            HStack(spacing: 8) {
                if room.busy || room.state.resuming { ProgressView() }
                Text("Show this to the room")
            }
        }
        .buttonStyle(.borderedProminent)
        .disabled(room.busy || room.state.resuming || session.state != .connected)
    }
}

extension View {
    /// The bar and preview sheet for one stream view.
    func roomHold(_ controller: ExternalDisplayController, topInset: CGFloat) -> some View {
        overlay(alignment: .top) { RoomHoldBar(controller: controller).padding(.top, topInset) }
            .sheet(isPresented: Binding(get: { controller.room.showsSheet && !controller.inputTargetsMonitor },
                                        set: { if !$0 { controller.room.keepHolding() } })) {
                NavigationStack {
                    RoomPreview(controller: controller)
                        .padding()
                        .navigationTitle("Room display held")
                        .navigationBarTitleDisplayMode(.inline)
                }
            }
    }
}
