import SwiftUI

/// Covers a frozen picture. The picture stays readable behind it, and only the
/// Resume button gives input back.
struct PictureHoldCard: View {
    @ObservedObject var session: StreamSession
    /// The frozen picture is on an external monitor, not behind this card.
    var onMonitor = false
    let close: () -> Void
    let resume: () -> Void
    @State private var canRetry = false
    @State private var armed = false
    @State private var announced = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var ready: Bool { session.inputHold == .ready }

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(ready ? 0 : 0.55)
                .ignoresSafeArea()
                .accessibilityHidden(true)
            ViewThatFits(in: .vertical) {
                card
                ScrollView { card }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: ready)
        .onAppear { announce("Picture paused. Input stopped.") }
        .task(id: ready) {
            armed = false
            guard ready else { return }
            if !announced {
                announced = true
                announce("Picture is current. Check it, then resume.")
            }
            // A finger still tapping the frozen picture must not land on Resume.
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            armed = true
        }
        .task {
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            canRetry = true
        }
    }

    private var card: some View {
        VStack(spacing: 14) {
            if ready {
                Text("Picture is current. Check it, then resume.").font(.headline)
                if onMonitor {
                    Text("Check the picture on the monitor, then resume on this device.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            } else {
                Text("Picture paused. Input stopped.").font(.headline)
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Waiting for a current picture…").font(.callout).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
            ViewThatFits(in: .horizontal) {
                HStack { buttons }
                VStack { buttons }
            }
        }
        .multilineTextAlignment(.center)
        .padding(22)
        .frame(maxWidth: 360)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24))
        .padding()
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }

    @ViewBuilder private var buttons: some View {
        Button("Close", action: close).buttonStyle(.bordered)
        if ready {
            Button("Resume", action: resume).buttonStyle(.borderedProminent).disabled(!armed)
        } else if canRetry && session.canRetry {
            Button("Retry now") { session.retryNow() }.buttonStyle(.borderedProminent)
        }
    }

    private func announce(_ text: LocalizedStringResource) {
        AccessibilityNotification.Announcement(String(localized: text)).post()
    }
}
