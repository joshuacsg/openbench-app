import SwiftUI

struct PowerSection: View {
    @ObservedObject var power: ViewerPower
    let viewOnly: Bool

    var body: some View {
        if power.hasSection {
            Section {
                // The Mac lists only what its owner turned on.
                if power.allowed.contains(.lock) {
                    PowerButton(title: "Lock Mac", symbol: "lock", question: "Lock this Mac? FastPort can’t unlock it for you.",
                                disabled: power.busy || viewOnly) { power.perform(.lock) }
                }
                if power.allowed.contains(.sleep) {
                    PowerButton(title: "Sleep Mac", symbol: "moon.zzz",
                                question: "Put this Mac to sleep? The stream will end and FastPort can’t wake it.",
                                disabled: power.busy || viewOnly) { power.perform(.sleep) }
                }
                // The footer says it while it lasts.
                if let report = power.report, !(viewOnly && report.outcome == .viewOnly) {
                    Label(report.message, systemImage: report.symbol).font(.callout)
                }
            } header: {
                Text("Lock and sleep")
            } footer: {
                if viewOnly {
                    Text("View only. The Mac’s owner turned off remote input.")
                } else {
                    Text("You may need to be at this Mac to unlock or wake it.")
                }
            }
        }
    }
}

private struct PowerButton: View {
    let title: LocalizedStringKey
    let symbol: String
    let question: LocalizedStringKey
    let disabled: Bool
    let confirmed: () -> Void
    @State private var asking = false

    var body: some View {
        Button { asking = true } label: { Label(title, systemImage: symbol) }
            .disabled(disabled)
            .confirmationDialog(question, isPresented: $asking, titleVisibility: .visible) {
                Button(title, role: .destructive, action: confirmed)
                Button("Cancel", role: .cancel) {}
            }
    }
}

private struct PowerNotice: ViewModifier {
    @ObservedObject var power: ViewerPower
    @ObservedObject var companion: ViewerCompanion
    @ObservedObject var session: StreamSession
    @Binding var sheet: Bool

    func body(content: Content) -> some View {
        content
            .onAppear { power.use(companion) }
            .onChange(of: sheet) { _, open in if open { power.refresh() } }
            .onChange(of: session.state) { _, state in
                switch state {
                case .failed:
                    // Without this the viewer keeps dialing a sleeping Mac.
                    guard power.streamLost() else { return }
                    sheet = false
                    session.disconnect()
                case .connected: power.streamStarted()
                default: break
                }
            }
            .overlay(alignment: .bottom) {
                if power.slept {
                    notice(String(localized: "The Mac was asked to sleep."), "moon.zzz")
                } else if let banner = power.banner, !sheet {
                    notice(banner, power.report?.symbol ?? "exclamationmark.triangle")
                        // The companion's own notices sit in the same place.
                        .padding(.bottom, companion.notice == nil && !companion.viewOnly ? 0 : 64)
                }
            }
    }

    private func notice(_ text: String, _ symbol: String) -> some View {
        Label(text, systemImage: symbol)
            .font(.callout.weight(.medium))
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .padding()
            .allowsHitTesting(false)
    }
}

extension View {
    func powerNotice(_ power: ViewerPower, companion: ViewerCompanion, session: StreamSession,
                     sheet: Binding<Bool>) -> some View {
        modifier(PowerNotice(power: power, companion: companion, session: session, sheet: sheet))
    }
}
