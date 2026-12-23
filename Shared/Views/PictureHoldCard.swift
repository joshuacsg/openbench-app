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
    @Environment(\.narrationFrame) private var narration

    private var ready: Bool { session.inputHold == .ready }
    private var checking: Bool { session.inputHold == .checking }

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(ready || checking ? 0 : 0.55)
                .ignoresSafeArea()
                .accessibilityHidden(true)
            ViewThatFits(in: .vertical) {
                card
                ScrollView { card }
            }
            // Stop stays above the card while a take records.
            .padding(.top, narration.height)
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
        .onChange(of: session.inputHold) { old, hold in
            if old == .checking, hold == .waiting { announce("Waiting for a current picture…") }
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
                    Text(checking ? "Checking the picture…" : "Waiting for a current picture…")
                        .font(.callout).foregroundStyle(.secondary)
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
        .keepsClear()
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

/// The same hold inside a sheet, which covers the card. Without it the only way
/// back to the card would throw away a draft.
struct PictureHoldNotice: View {
    @ObservedObject var session: StreamSession
    let resume: () -> Void

    var body: some View {
        if let hold = session.inputHold {
            VStack(alignment: .leading, spacing: 8) {
                Label("Picture paused. Input stopped.", systemImage: "pause.circle").font(.subheadline.weight(.medium))
                Text(hold == .ready ? "Picture is current. Check it, then resume."
                     : hold == .checking ? "Checking the picture…" : "Waiting for a current picture…")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Resume", action: resume).buttonStyle(.bordered).disabled(hold != .ready)
            }
            .accessibilityElement(children: .contain)
        }
    }
}

/// Says briefly that an action was dropped because the picture had aged.
struct StaleInputHint: View {
    @ObservedObject var session: StreamSession
    @State private var visible = false
    @State private var seen: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(session: StreamSession) {
        self.session = session
        _seen = State(initialValue: session.staleRefusals)
    }

    var body: some View {
        ZStack {
            if visible {
                Text("Not sent. The picture was out of date. Try again.")
                    .font(.callout.weight(.medium))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                    .environment(\.colorScheme, .dark)
                    .padding()
                    .transition(.opacity)
            }
        }
        .allowsHitTesting(false)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: visible)
        .task(id: session.staleRefusals) {
            guard session.staleRefusals != seen else { return }
            seen = session.staleRefusals
            if !visible {
                visible = true
                AccessibilityNotification.Announcement(
                    String(localized: "Not sent. The picture was out of date. Try again.")).post()
            }
            do { try await Task.sleep(for: .seconds(2.5)) } catch { return }
            visible = false
        }
    }
}
