import SwiftUI
import UIKit

struct RemoteCheckView: View {
    let source: RemoteCheckSource
    @ObservedObject var companion: ViewerCompanion
    @StateObject private var video: RemoteCheckVideo
    @StateObject private var model: RemoteCheckModel
    @State private var word = ""

    init(source: RemoteCheckSource, companion: ViewerCompanion) {
        self.source = source
        self.companion = companion
        let video = RemoteCheckVideo(source.session)
        _video = StateObject(wrappedValue: video)
        _model = StateObject(wrappedValue: RemoteCheckModel(companion: companion, mac: source.mac) { video.now })
    }

    var body: some View {
        ScrollViewReader { scroll in
            Form {
                if model.running { active } else { start }
                if let run = model.run { steps(run) }
                control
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
        .onAppear { video.start(); model.open() }
        .onDisappear { model.close(); video.stop() }
        .onChange(of: video.now) { _, _ in model.videoChanged() }
        .onChange(of: source.displayID, initial: true) { _, id in model.displayID = id }
        .onChange(of: model.result) { _, result in
            guard let result else { return }
            UIAccessibility.post(notification: .announcement, argument: result.summary)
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
            Text("Checks the picture and the paired link with a test tap and a test word. It sends no mouse or keyboard input to your Mac.")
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
                RemoteCheckPicture(video: video, region: model.region) { point, size in model.tap(point, in: size) }
                .aspectRatio(pictureAspect, contentMode: .fit)
                .listRowInsets(EdgeInsets())
                .id("picture")
                .accessibilityElement()
                .accessibilityLabel("Live picture of the test window")
                // VoiceOver has to touch the target itself. Aiming for the person
                // would prove nothing about the picture.
                .accessibilityDirectTouch(model.prompt == .tap)
            }
            prompt
        } footer: {
            Button("Stop the check", role: .cancel) { model.cancel() }.font(.callout)
        }
    }

    private var pictureAspect: CGFloat {
        guard model.region == nil, video.canvas.width > 0, video.canvas.height > 0 else {
            return RemoteCheckLayout.size.width / RemoteCheckLayout.size.height
        }
        return video.canvas.width / video.canvas.height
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
                    .onSubmit { model.type(word) }
                HStack {
                    Button("Send") { model.type(word) }
                        .buttonStyle(.borderedProminent)
                        .disabled(word.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Send test word") { model.type(expected) }.buttonStyle(.bordered)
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

    /// Always here, so no result can be read as covering it.
    private var control: some View {
        Section {
            LabeledContent("Mouse and keyboard control") { Text(RemoteCheckOutcome.notChecked.title) }
                .accessibilityElement(children: .combine)
        } footer: {
            Text("Real mouse and keyboard input uses the video connection. This check can’t test it without touching what is open on your Mac, so try it in the viewer.")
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
    let video: RemoteCheckVideo
    let region: RemoteCheckRegion?
    let tapped: (CGPoint, CGSize) -> Void

    /// Lives as long as the installed handler. If the viewer replaces the
    /// handler meanwhile, this is gone and there is nothing to restore.
    final class Tee {
        let previous: ((CVPixelBuffer, UInt64) -> Void)?
        init(_ previous: ((CVPixelBuffer, UInt64) -> Void)?) { self.previous = previous }
    }

    @MainActor final class Coordinator: NSObject {
        weak var tee: Tee?
        var video: RemoteCheckVideo?
        var tapped: ((CGPoint, CGSize) -> Void)?

        @objc func tap(_ recognizer: UITapGestureRecognizer) {
            guard let view = recognizer.view else { return }
            tapped?(recognizer.location(in: view), view.bounds.size)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> CropView {
        let view = CropView()
        let tee = Tee(video.onFrame)
        context.coordinator.tee = tee
        context.coordinator.video = video
        video.onFrame = { [weak renderer = view.renderer] buffer, time in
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
        if let tee = coordinator.tee { coordinator.video?.onFrame = tee.previous }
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
        case .tap: String(localized: "Test tap")
        case .word: String(localized: "Test word")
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
        case .vpn: String(localized: "Check that the VPN is on for both devices.")
        case .port: String(localized: "Check TCP port 9003 on this route.")
        case .reconnect: String(localized: "Stay on one network and run the check again.")
        case .tapTarget: String(localized: "Run the check again and tap the middle of the round target.")
        case .retype: String(localized: "Run the check again and type the word exactly as shown.")
        case .answer: String(localized: "Nobody answered in time. Run the check again when you’re ready.")
        case .uncover: String(localized: "Move other windows away from the test window on the Mac.")
        case .reopen: String(localized: "Open Remote check in FastPort Host on your Mac again.")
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

extension RemoteCheckResult {
    /// Says what was tested. A bare "Passed" would seem to include the mouse and
    /// keyboard.
    var summary: String {
        if outcome == .passed { return String(localized: "Picture and paired link passed") }
        guard let failure else { return outcome.title }
        return "\(failure.title): \(outcome.title)"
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
        return "\(result.summary) \(time)"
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
