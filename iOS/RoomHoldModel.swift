import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Runs RoomHold for the monitor's stream: keeps the picture the room was
/// showing, and proves there is a current one before handing the room back.
@MainActor
final class RoomHoldModel: ObservableObject {
    @Published private(set) var state = RoomHold()
    @Published private(set) var picture: CGImage?
    @Published private(set) var notice: String?
    /// The picture is being kept, just before a hold starts.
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

    /// Tapped "Show this to the room" and not live yet.
    var waiting: Bool { state.asking != nil || state.resuming }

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
        // Still in the preview, so the tap failed. Keep holding says nothing.
        if old.asking != nil, !waiting, next.previewing { missingPicture() }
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
        guard state.previewing, !waiting else { return }
        handle(.ask)
        guard let request = state.asking else { return missingPicture() }
        notice = nil
        Task {
            let current = await session.currentPicture() != nil
            // Keep holding may have withdrawn this tap, and a new preview
            // may be open by now. That one needs its own tap.
            guard state.asking == request else { return }
            handle(.confirm(request: request, current: current))
            guard state.resuming else { return }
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
