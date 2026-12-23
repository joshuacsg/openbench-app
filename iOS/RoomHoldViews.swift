import SwiftUI
import UIKit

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
    @Environment(\.colorScheme) private var colorScheme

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
                if room.state.engaged && !room.state.roomDrawsVideo && session.state == .connected && session.identity.showsPicture {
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
        // The pad around it is black, whatever the iPad's appearance.
        .environment(\.colorScheme, abovePad ? .dark : colorScheme)
        .onAppear { room.preview() }
        .onDisappear { room.keepHolding() }
    }

    @ViewBuilder private var buttons: some View {
        if !abovePad {
            Button("Keep holding") { room.keepHolding() }.buttonStyle(.bordered)
        }
        Button { room.showToRoom() } label: {
            HStack(spacing: 8) {
                if room.waiting { ProgressView() }
                Text("Show this to the room")
            }
        }
        .buttonStyle(.borderedProminent)
        .disabled(room.waiting || session.state != .connected)
    }
}

extension View {
    /// The preview sheet for one stream view. Trackpad mode shows it above the pad instead.
    func roomPreview(_ controller: ExternalDisplayController) -> some View {
        sheet(isPresented: Binding(get: { controller.room.showsSheet && !controller.inputTargetsMonitor },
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
