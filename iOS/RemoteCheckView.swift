import SwiftUI
import UIKit

/// What the check borrows from the open stream.
@MainActor
struct RemoteCheckSource {
    let session: StreamSession
    let input: InputManager
    let mac: String
    let displayID: UInt32?
}

struct RemoteCheckView: View {
    let source: RemoteCheckSource
    @ObservedObject var companion: ViewerCompanion
    @ObservedObject private var session: StreamSession
    @ObservedObject private var facts: ConnectionFacts
    @StateObject private var underlay: DeviceUnderlay
    @StateObject private var model: RemoteCheckModel
    @State private var word = ""

    init(source: RemoteCheckSource, companion: ViewerCompanion) {
        self.source = source
        self.companion = companion
        session = source.session
        facts = source.session.facts
        let underlay = DeviceUnderlay()
        _underlay = StateObject(wrappedValue: underlay)
        _model = StateObject(wrappedValue: RemoteCheckModel(companion: companion, mac: source.mac) {
            Self.video(source, underlay)
        })
    }

    private static func video(_ source: RemoteCheckSource, _ underlay: DeviceUnderlay) -> RemoteCheckModel.Video {
        RemoteCheckModel.Video(connected: source.session.state == .connected, ready: source.session.videoReady,
                               route: source.session.facts.route?.over(underlay.current))
    }

    var body: some View {
        ScrollViewReader { scroll in
            Form {
                if model.running { active } else { start }
                if let run = model.run { steps(run) }
                if let power = model.power { warnings(power) }
                history
            }
            .onChange(of: model.prompt) { _, prompt in
                word = ""
                // Every prompt is about the picture, so keep it in view. The keyboard
                // would cover it, so it waits for a tap on the field.
                withAnimation(UIAccessibility.isReduceMotionEnabled ? nil : .default) { scroll.scrollTo("picture", anchor: .top) }
                if let text = announcement(prompt) { UIAccessibility.post(notification: .announcement, argument: text) }
            }
        }
        .navigationTitle("Remote check")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { underlay.start(); model.open() }
        .onDisappear { model.close(); underlay.stop() }
        .onChange(of: Self.video(source, underlay)) { _, _ in model.videoChanged() }
        .onChange(of: source.displayID, initial: true) { _, id in model.displayID = id }
        .onChange(of: model.result) { _, result in
            guard let result else { return }
            UIAccessibility.post(notification: .announcement, argument: result.outcome.title)
        }
    }

    // MARK: - Before a check

    @ViewBuilder private var start: some View {
        Section {
            Button { model.start() } label: {
                Label("Run remote check", systemImage: "checklist")
            }
            .disabled(model.availability != .ready)
            if let text = blocked { Text(text).font(.callout).foregroundStyle(.secondary) }
        } footer: {
            Text("Checks the picture, a tap and one typed word in a test window on your Mac. It never opens or changes a document.")
        }
    }

    private var blocked: LocalizedStringKey? {
        switch model.availability {
        case .ready: nil
        case .windowClosed: "Open Remote check in FastPort Host on your Mac first."
        case .outdatedHost: "Update FastPort Host on your Mac to run this check."
        case .noDisplay: "Choose one display in the viewer first."
        case .notConnected: "Connect to the Mac first."
        }
    }

    // MARK: - During a check

    @ViewBuilder private var active: some View {
        Section {
            if model.run?.current == .picture || model.run?.current == .tap || model.run?.current == .word {
                RemoteCheckPicture(session: session, region: model.region, canvas: session.canvasSize) { point, size in
                    tap(point, size)
                }
                .aspectRatio(pictureAspect, contentMode: .fit)
                .listRowInsets(EdgeInsets())
                .id("picture")
                .accessibilityElement()
                .accessibilityLabel("Live picture of the test window")
                .accessibilityAddTraits(model.prompt == .tap ? .isButton : [])
                .accessibilityAction { tapTarget() }
            }
            prompt
        } footer: {
            Button("Stop the check", role: .cancel) { model.cancel() }.font(.callout)
        }
    }

    private var pictureAspect: CGFloat {
        guard model.region == nil, session.canvasSize.width > 0, session.canvasSize.height > 0 else {
            return RemoteCheckLayout.size.width / RemoteCheckLayout.size.height
        }
        return session.canvasSize.width / session.canvasSize.height
    }

    @ViewBuilder private var prompt: some View {
        switch model.prompt {
        case .waiting:
            HStack(spacing: 10) { ProgressView(); Text("Waiting for the Mac…") }
        case .code(let options, let attempt):
            VStack(alignment: .leading, spacing: 12) {
                Text(attempt == 1 ? "Which code does the test window show?" : "That wasn’t the code. Which one does it show now?")
                    .font(.headline)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 88))], spacing: 10) {
                    ForEach(options, id: \.self) { code in
                        Button { model.choose(code) } label: {
                            Text(verbatim: code).monospacedDigit().frame(maxWidth: .infinity, minHeight: 32)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                Button("I can’t see a code") { model.choose(nil) }.buttonStyle(.borderless)
            }
            .padding(.vertical, 4)
        case .tap:
            Text("Tap the round target in the picture above.").font(.headline)
        case .word(let expected, let attempt):
            VStack(alignment: .leading, spacing: 12) {
                Text(attempt == 1 ? "Type the word shown in the test window." : "That wasn’t the word. Type it once more.")
                    .font(.headline)
                TextField("Word", text: $word)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                    .submitLabel(.send)
                    .onSubmit { send(word) }
                HStack {
                    Button("Send") { send(word) }
                        .buttonStyle(.borderedProminent)
                        .disabled(word.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Send test word") { send(expected) }.buttonStyle(.bordered)
                }
            }
            .padding(.vertical, 4)
        }
    }

    private func announcement(_ prompt: RemoteCheckModel.Prompt) -> String? {
        switch prompt {
        case .waiting: nil
        case .code: String(localized: "Which code does the test window show?")
        case .tap: String(localized: "Tap the round target in the picture above.")
        case .word: String(localized: "Type the word shown in the test window.")
        }
    }

    /// VoiceOver activates the picture as a whole, so aim for it.
    private func tapTarget() {
        tap(RemoteCheckLayout.targetCentre, RemoteCheckLayout.size)
    }

    /// Only a point inside the test window can be sent. The Mac doesn't arm this
    /// step without having told us where that is.
    private func tap(_ point: CGPoint, _ size: CGSize) {
        guard model.permits(.tap),
              let pixel = model.region?.pixel(point, in: size, canvas: session.canvasSize) else { return }
        source.input.mouseMove(x: pixel.x, y: pixel.y)
        Task {
            // The engine clicks wherever the pointer is, so let the move land.
            try? await Task.sleep(for: .milliseconds(80))
            guard model.permits(.tap) else { return }
            source.input.mouseButton(0, pressed: true)
            source.input.mouseButton(0, pressed: false)
        }
    }

    /// Return is never sent, and nothing longer than a word is.
    private func send(_ text: String) {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines).filter { !$0.isNewline }
        guard model.permits(.word), (1...20).contains(line.count) else { return }
        source.input.textInput(line)
        word = ""
    }

    // MARK: - Result

    @ViewBuilder private func steps(_ run: RemoteCheckRun) -> some View {
        Section {
            ForEach(RemoteCheckStep.allCases, id: \.self) { step in
                LabeledContent {
                    if let outcome = run.outcome(step) {
                        Text(outcome.title).foregroundStyle(outcome.color)
                    } else if run.current == step {
                        ProgressView()
                    }
                } label: {
                    Text(step.title)
                }
                .accessibilityElement(children: .combine)
            }
            if let stage = run.reason?.stage { Text(stage.explanation()).font(.callout) }
            if let repair = run.repair {
                Label(repair.text, systemImage: "wrench.and.screwdriver").font(.callout)
            }
            if let result = model.result {
                LabeledContent("Time") { Text(result.date, format: .dateTime.day().month().hour().minute()) }
                LabeledContent("Route") { Text(result.route.title) }
            }
        } header: {
            Text("Steps")
        } footer: {
            if run.finished { Text("This result covers one route at one time.") }
        }
    }

    @ViewBuilder private func warnings(_ power: RemoteCheckPower) -> some View {
        let lines = power.warnings
        if !lines.isEmpty {
            Section("Power on the Mac") {
                ForEach(lines, id: \.self) { Label($0, systemImage: "bolt.badge.clock").font(.callout) }
            }
        }
    }

    private var history: some View {
        Section {
            ForEach(model.rows) { row in
                LabeledContent {
                    Text(row.status()).foregroundStyle(row.color())
                        .multilineTextAlignment(.trailing)
                } label: {
                    Text(ConnectionRoute(kind: row.kind, underlay: row.underlay).title)
                }
                .accessibilityElement(children: .combine)
            }
        } header: {
            Text("Saved results")
        }
    }
}

/// The same decoded frames the viewer shows, cropped to the test window. The
/// viewer's own picture keeps receiving them.
private struct RemoteCheckPicture: UIViewRepresentable {
    let session: StreamSession
    let region: RemoteCheckRegion?
    let canvas: CGSize
    let tapped: (CGPoint, CGSize) -> Void

    /// Lives as long as the installed handler. If the viewer replaces the
    /// handler meanwhile, this is gone and there is nothing to restore.
    final class Tee {
        let previous: ((CVPixelBuffer, UInt64) -> Void)?
        init(_ previous: ((CVPixelBuffer, UInt64) -> Void)?) { self.previous = previous }
    }

    @MainActor final class Coordinator: NSObject {
        weak var tee: Tee?
        var session: StreamSession?
        var tapped: ((CGPoint, CGSize) -> Void)?

        @objc func tap(_ recognizer: UITapGestureRecognizer) {
            guard let view = recognizer.view else { return }
            tapped?(recognizer.location(in: view), view.bounds.size)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> CropView {
        let view = CropView()
        let tee = Tee(session.onDecodedFrame)
        context.coordinator.tee = tee
        context.coordinator.session = session
        session.onDecodedFrame = { [weak renderer = view.renderer] buffer, time in
            tee.previous?(buffer, time)
            renderer?.enqueue(buffer)
        }
        view.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tap)))
        return view
    }

    func updateUIView(_ view: CropView, context: Context) {
        context.coordinator.tapped = tapped
        view.region = region
        view.setNeedsLayout()
    }

    static func dismantleUIView(_ view: CropView, coordinator: Coordinator) {
        if let tee = coordinator.tee { coordinator.session?.onDecodedFrame = tee.previous }
    }

    final class CropView: UIView {
        let renderer = MetalRenderer()
        var region: RemoteCheckRegion?

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            clipsToBounds = true
            if let renderer { layer.addSublayer(renderer.metalLayer) }
        }

        required init?(coder: NSCoder) { fatalError() }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let region else { renderer?.setFrame(bounds); return }
            let size = CGSize(width: bounds.width / region.width, height: bounds.height / region.height)
            renderer?.metalLayer.contentsGravity = .resize
            renderer?.setFrame(CGRect(x: -region.x * size.width, y: -region.y * size.height,
                                      width: size.width, height: size.height))
        }

        deinit { renderer?.stop() }
    }
}

// MARK: - Wording

extension RemoteCheckStep {
    var title: String {
        switch self {
        case .connection: String(localized: "Connection")
        case .companion: String(localized: "Mac companion")
        case .picture: String(localized: "Picture")
        case .tap: String(localized: "Tap")
        case .word: String(localized: "Word")
        }
    }
}

extension RemoteCheckOutcome {
    var title: String {
        switch self {
        case .passed: String(localized: "Passed")
        case .failed: String(localized: "Failed")
        case .notChecked: String(localized: "Not checked")
        }
    }

    var color: Color {
        switch self {
        case .passed: .green
        case .failed: .red
        case .notChecked: .secondary
        }
    }
}

extension RemoteCheckRepair {
    var text: String {
        switch self {
        case .screenRecording: String(localized: "Allow Screen Recording for FastPort Host on the Mac.")
        case .accessibility: String(localized: "Allow Accessibility for FastPort Host on the Mac.")
        case .vpn: String(localized: "Check that the VPN is on for both devices.")
        case .port: String(localized: "Check TCP port 9003 on this route.")
        case .reconnect: String(localized: "Stay on one network and run the check again.")
        case .tapTarget: String(localized: "Run the check again and tap the middle of the round target.")
        case .uncover: String(localized: "Move other windows away from the test window on the Mac.")
        case .secureInput: String(localized: "Close password prompts on the Mac and run the check again.")
        case .reopen: String(localized: "Open Remote check in FastPort Host on your Mac again.")
        case .restartStream: String(localized: "Turn Stream off and on in FastPort Host, then run the check again.")
        }
    }
}

extension ConnectionRoute {
    var title: String {
        switch (kind, underlay) {
        case (.loopback, _): String(localized: "This device")
        case (.localNetwork, _): String(localized: "Local network")
        case (.vpn, .wifi): String(localized: "VPN, device on Wi-Fi")
        case (.vpn, .cellular): String(localized: "VPN, device on cellular")
        case (.vpn, .unknown): String(localized: "VPN, network unknown")
        case (.cellular, _): String(localized: "Cellular without VPN")
        case (.unknown, _): String(localized: "Unknown route")
        }
    }
}

extension RemoteCheckRow {
    func color(at now: Date = .now) -> Color {
        guard let result, !result.isStale(at: now) else { return .secondary }
        return result.outcome.color
    }

    func status(at now: Date = .now) -> String {
        guard let result else { return RemoteCheckOutcome.notChecked.title }
        if result.isStale(at: now) {
            let age = result.date.formatted(.relative(presentation: .numeric, unitsStyle: .wide))
            return String(localized: "Checked \(age)")
        }
        let time = result.date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
        return "\(result.outcome.title) \(time)"
    }
}

extension RemoteCheckPower {
    var warnings: [String] {
        var lines: [String] = []
        if onBattery {
            if let percent { lines.append(String(localized: "This Mac is on battery (\(percent)%).")) }
            else { lines.append(String(localized: "This Mac is on battery.")) }
        }
        switch idleSleepMinutes {
        case nil: lines.append(String(localized: "Couldn’t read the sleep setting."))
        case 0?: break
        case 1?: lines.append(String(localized: "This Mac is set to sleep after 1 minute."))
        case let minutes?: lines.append(String(localized: "This Mac is set to sleep after \(minutes) minutes."))
        }
        if hasLid { lines.append(String(localized: "Closing the lid can still put this Mac to sleep.")) }
        return lines
    }
}
