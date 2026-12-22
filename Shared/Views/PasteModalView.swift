#if canImport(UIKit)
import SwiftUI
import Speech
import AVFoundation

/// Deliberately local. No partial transcript or audio is forwarded to the Mac.
@MainActor
private final class ReviewDictation: ObservableObject {
    @Published var draft = ""
    @Published private(set) var listening = false
    @Published private(set) var requesting = false
    @Published private(set) var warning: String?
    @Published private(set) var usedVoice = false

    private let audio = AVAudioEngine()
    private var hasTap = false
    private var ownsAudioSession = false
    private var task: SFSpeechRecognitionTask?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var generation = UUID()

    func start(locale: Locale) async {
        guard !requesting && !listening else { return }
        warning = nil
        guard let recognizer = SFSpeechRecognizer(locale: locale),
              recognizer.supportsOnDeviceRecognition, recognizer.isAvailable else {
            warning = String(localized: "On-device dictation is unavailable for this language. Try another language or type your draft.")
            return
        }
        let current = UUID()
        generation = current
        requesting = true
        let permission = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in continuation.resume(returning: status) }
        }
        guard generation == current else { return }
        guard permission == .authorized, await AVAudioApplication.requestRecordPermission() else {
            requesting = false
            warning = String(localized: "Allow Microphone and Speech Recognition in Settings to dictate.")
            return
        }
        guard current == generation, !Task.isCancelled else { return }
        requesting = false
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement)
            try session.setActive(true)
            ownsAudioSession = true
            let pending = SFSpeechAudioBufferRecognitionRequest()
            pending.requiresOnDeviceRecognition = true
            pending.shouldReportPartialResults = true
            pending.addsPunctuation = true
            request = pending
            let input = audio.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { throw CocoaError(.featureUnsupported) }
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                pending.append(buffer)
            }
            hasTap = true
            audio.prepare()
            try audio.start()
            listening = true
            let prefix = draft.isEmpty || draft.last?.isWhitespace == true ? draft : draft + " "
            task = recognizer.recognitionTask(with: pending) { [weak self] result, error in
                let words = result?.bestTranscription.formattedString
                let finished = result?.isFinal == true
                Task { @MainActor in
                    guard let self, self.generation == current else { return }
                    if let words, !words.isEmpty {
                        self.draft = prefix + words
                        self.usedVoice = true
                    }
                    if error != nil || finished {
                        self.stop()
                        if error != nil {
                            self.warning = String(localized: "Dictation stopped. Review your draft or try again.")
                        }
                    }
                }
            }
        } catch {
            stop()
            warning = String(localized: "Couldn’t start the microphone. Check your audio input and try again.")
        }
    }

    func stop() {
        generation = UUID()
        if hasTap { audio.inputNode.removeTap(onBus: 0); hasTap = false }
        audio.stop()
        request?.endAudio()
        task?.cancel()
        task = nil
        request = nil
        if ownsAudioSession {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            ownsAudioSession = false
        }
        listening = false
        requesting = false
    }
}

struct PasteModalView: View {
    let destination: String
    let initialText: String
    let connected: Bool
    /// Where the text goes.
    @ObservedObject var session: StreamSession
    let resume: () -> Void
    @Binding var history: [String]
    @ObservedObject var companion: ViewerCompanion
    /// Returns whether it was sent. If not, the draft stays.
    let onSend: (String) -> Bool
    @State private var refused = false
    @State private var copying = false
    @State private var copyFailed = false
    @StateObject private var voice = ReviewDictation()
    @AppStorage("dictation.locale") private var language = Locale.current.identifier
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var minimumDraftHeight: CGFloat = 72
    @FocusState private var isFocused: Bool
    @State private var didLoad = false
    @State private var confirmNewlines = false
    @State private var appendReturn = false

    private static let languages = SFSpeechRecognizer.supportedLocales().sorted {
        label($0).localizedCaseInsensitiveCompare(label($1)) == .orderedAscending
    }
    private static func label(_ locale: Locale) -> String {
        Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
    }

    var body: some View {
        NavigationStack {
            let stacked = dynamicTypeSize.isAccessibilitySize
            let row = stacked
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout())
            let review = VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label(destination, systemImage: "desktopcomputer").lineLimit(1)
                    Spacer()
                    if !history.isEmpty {
                        Menu {
                            ForEach(history, id: \.self) { previous in
                                Button(String(previous.prefix(70))) { voice.draft = previous }
                            }
                            Divider()
                            Button("Clear history", role: .destructive) { history.removeAll() }
                        } label: {
                            Label("Session history", systemImage: "clock.arrow.circlepath")
                                .labelStyle(.iconOnly)
                        }
                        .disabled(voice.listening)
                    }
                }
                .font(.subheadline)
                TextEditor(text: $voice.draft)
                    .focused($isFocused)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 14))
                    .accessibilityLabel("Draft")
                    .disabled(voice.listening)
                    .frame(minHeight: stacked ? minimumDraftHeight : 72)
                row {
                    Button {
                        if voice.listening { voice.stop() }
                        else {
                            isFocused = false
                            Task { await voice.start(locale: Locale(identifier: language)) }
                        }
                    } label: {
                        Label(voice.listening ? "Stop" : "Dictate", systemImage: voice.listening ? "stop.fill" : "mic.fill")
                    }
                    .buttonStyle(.bordered)
                    .tint(voice.listening ? .red : .accentColor)
                    .disabled(voice.requesting)
                    if !stacked { Spacer() }
                    Menu {
                        ForEach(Self.languages, id: \.identifier) { locale in
                            Button(Self.label(locale)) { language = locale.identifier }
                        }
                    } label: {
                        Label(Self.label(Locale(identifier: language)), systemImage: "globe").lineLimit(stacked ? nil : 1)
                    }
                    .disabled(voice.listening || voice.requesting)
                }
                if session.inputHold != nil {
                    PictureHoldNotice(session: session, resume: resume)
                } else {
                    Text(statusMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                row {
                    Button("Type") { prepare(returnKey: false) }.buttonStyle(.bordered)
                    if !stacked { Spacer() }
                    Button("Type and Return") { prepare(returnKey: true) }.buttonStyle(.borderedProminent)
                }
                .disabled(!connected || voice.draft.isEmpty || !fits || voice.listening || voice.requesting)
            }
            Group {
                if stacked {
                    ScrollView { review }
                } else {
                    review
                }
            }
            .disabled(copying)
            .interactiveDismissDisabled(copying)
            .padding()
            .navigationTitle("Review text")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(copying) }
                if companion.ready {
                    ToolbarItem(placement: .confirmationAction) {
                        Button {
                            copying = true
                            companion.sendText(voice.draft) { copied in
                                copying = false
                                if copied { dismiss() } else { copyFailed = true }
                            }
                        } label: {
                            if copying { ProgressView() }
                            else { Label("Copy to Mac", systemImage: "doc.on.clipboard") }
                        }
                        .disabled(copying || !connected || !CompanionClipboard.valid(voice.draft)
                                  || voice.listening || voice.requesting)
                    }
                }
            }
            .alert("The Mac didn’t confirm the copy.", isPresented: $copyFailed) {
                Button("OK", role: .cancel) {}
            }
            .confirmationDialog("Line breaks press Return on the Mac and may submit commands.", isPresented: $confirmNewlines, titleVisibility: .visible) {
                Button("Send with line breaks") { send() }
                Button("Cancel", role: .cancel) {}
            }
            .onAppear {
                if !didLoad { voice.draft = initialText; didLoad = true }
                isFocused = initialText.isEmpty
            }
            .onChange(of: phase) { _, value in
                if value == .background || (value != .active && voice.listening) { voice.stop() }
            }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { _ in
                if voice.listening { voice.stop() }
            }
            .onDisappear { voice.stop() }
            .onChange(of: voice.draft) { refused = false }
            .onChange(of: session.inputHold) { refused = false }
        }
    }

    private var statusMessage: String {
        if !session.videoReady { return String(localized: "Waiting for the Mac to reconnect.") }
        if refused { return String(localized: "Not sent. The picture was out of date. Try again.") }
        if let warning = voice.warning { return warning }
        if companion.ready, !fits, CompanionClipboard.valid(voice.draft) {
            return String(localized: "Too long to type. Use Copy to Mac to put this text on its clipboard.")
        }
        return fits
            ? String(localized: "Dictation stays on this device. Only the text you send goes to your Mac.")
            : String(localized: "This draft is too long for a single message. Shorten it or send a text file.")
    }

    // Keep text and any requested Return in one control datagram. Splitting
    // across unreliable packets could submit a reordered or partial command.
    private var fits: Bool {
        guard voice.draft.utf8.count < 1100 else { return false }
        return (ControlMessage.textInput(text: voice.draft + "\n").toJSON()?.count ?? 1101) <= 1100
    }

    private func prepare(returnKey: Bool) {
        appendReturn = returnKey
        if voice.draft.contains(where: \.isNewline) { confirmNewlines = true }
        else { send() }
    }

    private func send() {
        guard fits && !voice.draft.isEmpty else { return }
        guard connected, onSend(voice.draft + (appendReturn ? "\n" : "")) else {
            refused = true
            return
        }
        if voice.usedVoice {
            history.removeAll { $0 == voice.draft }
            history = Array(([voice.draft] + history).prefix(100))
        }
        dismiss()
    }
}
#endif
