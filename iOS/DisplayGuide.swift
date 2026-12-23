import SwiftUI

/// Runs the clocks behind the display hint and the one-time workspace start.
/// The rules live in DisplayHint and WorkspaceStart, where they can be tested.
@MainActor
final class DisplayGuide: ObservableObject {
    @Published private(set) var hint = DisplayHint()
    @Published private(set) var start = WorkspaceStart()
    private var hintClock: Task<Void, Never>?
    private var startClock: Task<Void, Never>?
    private var conditions = WorkspaceStart.Conditions()
    /// Sends the start request. Set once by the stream view.
    var begin: ((AdaptiveRequest) -> Void)?

    // MARK: Hint

    func update(_ scene: DisplayHint.Scene) {
        change { $0.update(scene, now: .now) }
    }

    func dismissHint() { change { $0.dismiss() } }

    func follow(from spot: ViewerSpot) -> UInt32? { change { $0.follow(from: spot) } }

    func goBack() -> ViewerSpot? { change { $0.goBack() } }

    func arrived() { if hint.returning != nil { change { $0.arrived() } } }

    @discardableResult
    private func change<Result>(_ body: (inout DisplayHint) -> Result) -> Result {
        var next = hint
        let result = body(&next)
        if next != hint { hint = next }
        hintClock?.cancel()
        if let due = next.due {
            hintClock = Task { [weak self] in
                do { try await Task.sleep(until: due, clock: .continuous) } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.update(self.hint.scene)
            }
        }
        return result
    }

    // MARK: Workspace start

    func arm() { start.arm() }

    func cancelStart() {
        guard start.phase == .armed || start.phase == .waiting else { return }
        startClock?.cancel()
        start.cancel()
    }

    func update(_ next: WorkspaceStart.Conditions) {
        conditions = next
        guard start.phase != .idle, start.phase != .done else { return }
        var machine = start
        let request = machine.update(next, at: .now)
        if machine != start { start = machine }
        startClock?.cancel()
        if let request { begin?(request) }
        guard let due = start.due else { return }
        startClock = Task { [weak self] in
            do { try await Task.sleep(until: due, clock: .continuous) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.update(self.conditions)
        }
    }
}

/// Gives the temporary display the shape of the viewer. Asks first when that
/// would cut off sound, because every resize restarts the stream.
struct ResizeToFitButton: View {
    @ObservedObject var companion: ViewerCompanion
    let request: AdaptiveRequest?
    @State private var confirming = false

    var body: some View {
        Button {
            if companion.listening || companion.sharingMicrophone { confirming = true }
            else { companion.resizeNow(request) }
        } label: {
            Label("Resize Mac to fit", systemImage: "aspectratio")
        }
        .alert("Resize Mac to fit", isPresented: $confirming) {
            Button("Resize") { companion.resizeNow(request) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(companion.listening ? "Resizing restarts the stream and stops Mac audio."
                                     : "Resizing restarts the stream and stops the microphone.")
        }
    }
}

/// Short messages over the top of the picture. Each goes away by itself or by
/// a control it carries, and none of them moves the picture.
struct DisplayNotices: View {
    @ObservedObject var guide: DisplayGuide
    @ObservedObject var companion: ViewerCompanion
    let displays: [DisplayInfo]
    let companionReachable: Bool
    let follow: () -> Void
    let goBack: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var suggestion: String? {
        guard let id = guide.hint.suggestion,
              let label = DisplayHint.label(for: id, in: displays.map { ($0.id, $0.name, $0.width, $0.height) })
        else { return nil }
        return String(localized: "Show on \(label)")
    }

    var body: some View {
        VStack(spacing: 8) {
            if guide.start.pending && companionReachable { preparing }
            if suggestion != nil || guide.hint.back != nil { hint }
            if companion.resume != nil {
                ListeningCard(companion: companion)
                    .padding(14)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
                    .keepsTouches()
            }
        }
        .frame(maxWidth: 440)
        .padding(.horizontal, 12)
        .environment(\.colorScheme, .dark)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: guide.hint.suggestion)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: companion.resume)
        .onChange(of: suggestion) { _, text in
            if let text { UIAccessibility.post(notification: .announcement, argument: text) }
        }
    }

    private var preparing: some View {
        HStack(spacing: 10) {
            ProgressView()
            Text("Preparing your display…").font(.callout.weight(.medium))
            // Once the Mac has the request there is nothing left to skip.
            if guide.start.phase == .waiting {
                Button { guide.cancelStart() } label: {
                    Text("Skip").font(.callout.weight(.semibold))
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 44)
        .background(.regularMaterial, in: Capsule())
        .keepsTouches()
    }

    private var hint: some View {
        HStack(spacing: 4) {
            if let suggestion {
                Button(action: follow) {
                    Label(suggestion, systemImage: "display.2")
                        .frame(minHeight: 44).contentShape(Rectangle())
                }
            }
            if guide.hint.back != nil {
                Button(action: goBack) {
                    Label("Back", systemImage: "arrow.uturn.backward")
                        .frame(minHeight: 44).contentShape(Rectangle())
                }
                .padding(.leading, suggestion == nil ? 0 : 12)
            }
            if suggestion != nil {
                Button { guide.dismissHint() } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Dismiss")
            }
        }
        .font(.callout.weight(.semibold))
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .padding(.leading, 16)
        .padding(.trailing, suggestion == nil ? 16 : 2)
        .background(.regularMaterial, in: Capsule())
        .keepsTouches()
    }
}

/// Feeds the guide from the stream view, outside its already long body.
struct DisplayGuidance: ViewModifier {
    let guide: DisplayGuide
    let companion: ViewerCompanion
    let scene: DisplayHint.Scene
    let conditions: WorkspaceStart.Conditions

    func body(content: Content) -> some View {
        content
            .onChange(of: scene, initial: true) { _, next in
                // With one display there is nothing to point to, so the Mac
                // does not have to look.
                companion.wantsFocusedDisplay = next.enabled && next.displays.count > 1
                guide.update(next)
            }
            .onChange(of: conditions, initial: true) { _, next in guide.update(next) }
    }
}
