import Combine
import Foundation

extension StreamPriorityControl {
    /// Drive one viewer's stream, and its monitor's, until the person closes it.
    func follow(_ session: StreamSession, monitor: ExternalDisplayController,
                tellMac: @escaping (StreamPriorityMessage) -> Bool) {
        guard isTrial, watching == nil else { return }
        use(tellMac: tellMac, apply: { [weak session, weak monitor] preset in
            session?.sendControl(.setStreamSettings(fps: preset.fps, bitrateKbps: preset.bitrateKbps,
                                                    maxDimension: preset.maxDimension))
            monitor?.temporarySettings = (preset.fps, preset.bitrateKbps, preset.maxDimension)
            monitor?.applyStreamSettings(fps: preset.fps, bitrateKbps: preset.bitrateKbps,
                                         maxDimension: preset.maxDimension)
        }, restore: { [weak session, weak monitor] user, stream in
            if stream {
                session?.sendControl(.setStreamSettings(fps: user.fps, bitrateKbps: user.bitrateKbps,
                                                        maxDimension: user.maxDimension))
            }
            guard let monitor, monitor.temporarySettings != nil else { return }
            monitor.temporarySettings = nil
            monitor.applyStreamSettings(fps: user.fps, bitrateKbps: user.bitrateKbps,
                                        maxDimension: user.maxDimension)
        })
        session.storesWelcome = { [weak self] in self?.welcome(fps: $0, maxDimension: $1) ?? true }
        watching = session.$state.removeDuplicates().sink { [weak self, weak monitor] state in
            switch state {
            case .connected: self?.connected()
            case .disconnected:
                self?.ended()
                monitor?.temporarySettings = nil
            case .connecting, .failed: break
            }
        }
    }
}

#if canImport(UIKit)
import SwiftUI

/// The gear menu's section. The trial's launch argument decides if it exists.
struct StreamPrioritySection: View {
    @ObservedObject var control: StreamPriorityControl

    var body: some View {
        if control.isOffered {
            Section("Priority") {
                ForEach(StreamPriority.allCases) { option in
                    Button { control.choose(option) } label: {
                        HStack {
                            Text(verbatim: option.title)
                            if control.choice == option { Image(systemName: "checkmark") }
                        }
                    }
                    .disabled(!control.canChoose(option))
                }
                // Menus drop section footers. A plain text row stays readable.
                Text("Applies now and stays for this session. The connection can still reduce detail.")
            }
        }
    }
}

private struct StreamPriorityTrial: ViewModifier {
    let control: StreamPriorityControl
    @ObservedObject var companion: ViewerCompanion
    let session: StreamSession
    let external: ExternalDisplayController

    func body(content: Content) -> some View {
        content
            .onAppear {
                guard control.isTrial else { return }
                companion.onFeature(StreamPriorityMessage.feature) { [weak control] in control?.answered($0) }
                control.follow(session, monitor: external) { [weak companion] in
                    companion?.send($0, to: StreamPriorityMessage.feature) ?? false
                }
            }
            .onChange(of: companion.supports(StreamPriorityMessage.feature)) { _, supported in
                control.supportChanged(supported)
            }
    }
}

extension View {
    func streamPriorityTrial(_ control: StreamPriorityControl, companion: ViewerCompanion, session: StreamSession,
                             external: ExternalDisplayController) -> some View {
        modifier(StreamPriorityTrial(control: control, companion: companion, session: session, external: external))
    }
}
#endif
