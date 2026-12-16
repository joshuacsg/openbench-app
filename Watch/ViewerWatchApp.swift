import SwiftUI

@main
struct ViewerWatchApp: App {
    @Environment(\.scenePhase) private var phase
    @Environment(\.isLuminanceReduced) private var dimmed
    @StateObject private var remote = WatchRemote()

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                ScrollView {
                    VStack(spacing: 8) {
                        status
                        if let response = remote.response, response.state == .ready {
                            controls(response.actions)
                                .disabled(remote.busy)
                            if response.canLook == true {
                                Button { remote.look() } label: {
                                    if remote.looking {
                                        ProgressView()
                                    } else {
                                        Label("Look", systemImage: "eye")
                                    }
                                }
                                .disabled(remote.busy)
                                Text("One desktop snapshot").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        if let notice = remote.notice {
                            Text(notice).font(.caption2).foregroundStyle(.secondary)
                        }
                        Button("Refresh", systemImage: "arrow.clockwise") { remote.refresh() }
                            .disabled(remote.busy)
                    }
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 4)
                }
                .opacity(remote.frame == nil ? 1 : 0)
                .allowsHitTesting(remote.frame == nil)
                .accessibilityHidden(remote.frame != nil)
                .overlay {
                    if phase == .active, !dimmed, let frame = remote.frame {
                        Button { remote.dismissLook() } label: {
                            VStack {
                                Image(decorative: frame, scale: 1)
                                    .resizable()
                                    .scaledToFit()
                                Text("Tap to dismiss").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Dismiss snapshot")
                    }
                }
                .navigationTitle("FastPort")
                .privacySensitive()
            }
            .onChange(of: phase == .active && !dimmed, initial: true) { _, active in
                remote.setActive(active)
            }
        }
    }

    @ViewBuilder private var status: some View {
        switch remote.response?.state {
        case .ready:
            Label("Connected", systemImage: "checkmark.circle.fill")
                .font(.headline).foregroundStyle(.green)
        case .controlsOff:
            Text("Connected").font(.headline)
            Text("Enable Watch controls in the viewer.").font(.caption)
        case .multipleSessions:
            Text("Keep one session open on iPhone.")
        case .disconnected:
            Text("Connect to a host on iPhone.")
        case .unavailable:
            Text("Keep FastPort active on iPhone.")
        case nil:
            if remote.busy { ProgressView() }
        }
    }

    @ViewBuilder private func controls(_ allowed: Set<WatchAction>) -> some View {
        if !allowed.isDisjoint(with: [.previousSlide, .nextSlide]) {
            Text("Slides").font(.caption).foregroundStyle(.secondary)
            HStack {
                if allowed.contains(.previousSlide) {
                    Button("Previous slide", systemImage: "chevron.left") { remote.run(.previousSlide) }
                }
                if allowed.contains(.nextSlide) {
                    Button("Next slide", systemImage: "chevron.right") { remote.run(.nextSlide) }
                }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        if allowed.contains(.missionControl) {
            Button("Mission Control") { remote.run(.missionControl) }
                .font(.caption)
        }
    }
}
