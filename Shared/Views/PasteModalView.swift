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
        guard AudioDesk.shared.claim(.dictation, by: self, stop: { [weak self] in self?.stop() }) else {
            warning = String(localized: "Stop recording before you dictate.")
            return
        }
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
        AudioDesk.shared.release(.dictation, by: self)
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
    /// A draft reopened after an interruption. It needs a new target from the person.
    var resumed = false
    @ObservedObject var history: DictationHistory
    @ObservedObject var companion: ViewerCompanion
    @ObservedObject var reviewed: ViewerReviewedInput
    /// The older path. The Mac neither checks the destination nor confirms the
    /// text. Returns whether it was sent. If not, the draft stays.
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
    @State private var showHistory = false
    @State private var confirmReplace = false
    @State private var confirmUnchecked = false
    @State private var outcome: String?
    @State private var preparedPath = ViewerReviewedInput.Path.unchecked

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
                    Button { showHistory = true } label: {
                        Label("Dictation history", systemImage: "clock.arrow.circlepath")
                            .labelStyle(.iconOnly)
                    }
                    .disabled(voice.listening || voice.requesting)
                }
                .font(.subheadline)
                target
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
                // The keyboard leaves no room for it on a small phone.
                if reviewed.supported, session.inputHold == nil, stacked || !isFocused {
                    Text("The Mac checks the app, window and text field. It can’t tell apart tabs that share one field.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                row {
                    Button("Type") { prepare(returnKey: false) }.buttonStyle(.bordered)
                    if !stacked { Spacer() }
                    Button("Type and Return") { prepare(returnKey: true) }.buttonStyle(.borderedProminent)
                }
                .disabled(!canSend)
            }
            Group {
                if stacked {
                    ScrollView { review }
                } else {
                    review
                }
            }
            .disabled(copying || reviewed.sending)
            // A swipe reports its end too late to stop an answer. Cancel stops it at once.
            .interactiveDismissDisabled(copying || reviewed.sending || reviewed.lookingBeforeUnchecked)
            .padding()
            .privacySensitive()
            .navigationTitle("Review text")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { cancel() }.disabled(copying || reviewed.sending) }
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
                        .disabled(copying || reviewed.sending || !connected || !CompanionClipboard.valid(voice.draft)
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
            .confirmationDialog("Replace the unresolved draft?", isPresented: $confirmReplace, titleVisibility: .visible) {
                Button("Replace", role: .destructive) { send() }
                Button("Cancel", role: .cancel) {}
            } message: {
                if voice.draft.contains(where: \.isNewline) {
                    Text("Line breaks press Return on the Mac and may submit commands.")
                } else {
                    Text("Check the Mac before sending this again.")
                }
            }
            .confirmationDialog("The Mac can’t check where this text goes. Return is never sent.",
                                isPresented: $confirmUnchecked, titleVisibility: .visible) {
                Button("Type without checking") { typeUnchecked() }
                Button("Cancel", role: .cancel) {}
            } message: {
                if reviewed.pending.unresolved { Text("Check the Mac before sending this again.") }
            }
            .sheet(isPresented: $showHistory) {
                DictationHistoryView(history: history, draftIsEmpty: voice.draft.isEmpty) { voice.draft = $0 }
            }
            .onAppear {
                if !didLoad {
                    voice.draft = initialText
                    didLoad = true
                    reviewed.dropTarget()
                    if reviewed.supported, !resumed { reviewed.findTarget(accept: true) }
                }
                isFocused = initialText.isEmpty
            }
            .onChange(of: phase) { _, value in
                if value == .background || (value != .active && voice.listening) { voice.stop() }
            }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { _ in
                if voice.listening { voice.stop() }
            }
            .onChange(of: reviewed.pending) { _, pending in
                // A recovered answer arrives long after the tap that caused it.
                if !reviewed.sending, let summary = pending.item?.state.summary { announce(summary) }
            }
            .onDisappear { voice.stop(); reviewed.cancelUnchecked() }
            .onChange(of: voice.draft) { refused = false }
            .onChange(of: session.inputHold) { refused = false }
        }
    }

    @ViewBuilder private var target: some View {
        Group {
            if reviewed.path == .unchecked {
                Label("Destination not checked.", systemImage: "questionmark.circle")
            } else if reviewed.path == .waiting {
                HStack { ProgressView(); Text("Checking the destination…") }
            } else if reviewed.path == .lost {
                Text("Waiting for the Mac to reconnect.")
                // It also retries by itself, but at most every eight seconds.
                if companion.state != .missingCertificate {
                    Button("Try again") { companion.retryNow() }.buttonStyle(.bordered).disabled(!connected)
                }
                uncheckedChoice
            } else if reviewed.sending {
                HStack { ProgressView(); Text("Typing on the Mac…") }
            } else {
                switch reviewed.destination {
                case .bound(let found): Label("Types into \(found.label)", systemImage: "checkmark.shield")
                case .checking: HStack { ProgressView(); Text("Checking the destination…") }
                case .proposed(let found):
                    Label("Types into \(found.label)", systemImage: "text.cursor")
                    Button("Use this target") { reviewed.useProposedTarget() }.buttonStyle(.bordered)
                case .none: newTarget
                case .noAnswer:
                    Text("The Mac didn’t answer. Try again.")
                    newTarget
                case .refused(let refusal):
                    Text(refusal.message)
                    newTarget
                    if refusal == .unsupported { uncheckedChoice }
                }
            }
        }
        .font(.footnote)
    }

    @ViewBuilder private var uncheckedChoice: some View {
        Button("Type without checking") { confirmUnchecked = true }
            .buttonStyle(.bordered)
            .disabled(!canType || voice.draft.contains(where: \.isNewline))
        if voice.draft.contains(where: \.isNewline) {
            Text("Remove line breaks to type without checking.").foregroundStyle(.secondary)
        }
    }

    private var newTarget: some View {
        Button("Review new target") {
            outcome = nil
            reviewed.findTarget(accept: false) { found in
                if case .proposed(let target) = found { announce(String(localized: "Types into \(target.label)")) }
                if case .refused(let refusal) = found { announce(refusal.message) }
            }
        }
        .buttonStyle(.bordered)
        .disabled(!connected)
    }

    private var canType: Bool {
        connected && !voice.draft.isEmpty && fits && !voice.listening && !voice.requesting && !reviewed.sending
    }

    private var canSend: Bool {
        guard canType else { return false }
        switch reviewed.path {
        case .unchecked: return true
        case .waiting, .lost: return false
        case .checked: if case .bound = reviewed.destination { return true } else { return false }
        }
    }

    private func announce(_ text: String) {
        UIAccessibility.post(notification: .announcement, argument: text)
    }

    private var statusMessage: String {
        if refused, session.videoReady, !companion.viewOnly { return String(localized: "Not sent. The picture was out of date. Try again.") }
        if let outcome { return outcome }
        if let item = reviewed.pending.item, item.state == .unknown || item.text == voice.draft,
           let summary = item.state.summary {
            return summary
        }
        if companion.viewOnly { return String(localized: "View only. The Mac’s owner turned off remote input.") }
        if !session.videoReady { return String(localized: "Waiting for the Mac to reconnect.") }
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
        preparedPath = reviewed.path
        outcome = nil
        if reviewed.pending.unresolved { confirmReplace = true }
        else if voice.draft.contains(where: \.isNewline) { confirmNewlines = true }
        else { send() }
    }

    private func send() {
        // A confirmation can stay open while the paired link comes or goes.
        guard canSend, reviewed.path == preparedPath else { return }
        guard preparedPath == .checked else {
            sendUnchecked(returnKey: appendReturn)
            return
        }
        let text = voice.draft
        refused = !reviewed.send(text, returnKey: appendReturn) { state in
            if state.countsAsSent { remember(text) }
            switch state {
            case .known(let result):
                reviewed.discard()
                let message = result.message(direct: true)
                announce(message)
                switch result.outcome {
                case .typed, .typedWithReturn: dismiss()
                case .typedNoReturn, .stopped, .refused: outcome = message
                }
            case .unknown: break // statusMessage shows it for as long as it is unresolved.
            case .notReceived, .sending: outcome = state.message
            }
        }
    }

    private func sendUnchecked(returnKey: Bool) {
        let text = voice.draft
        guard onSend(text + (returnKey ? "\n" : "")) else {
            refused = true
            return
        }
        remember(text)
        reviewed.sentUnchecked(text, returnKey: returnKey)
        companion.show(String(localized: "Sent. The Mac doesn’t confirm typed text."))
        dismiss()
    }

    private func cancel() {
        reviewed.cancelUnchecked()
        dismiss()
    }

    /// Look once more first. The focus may have reached a password field or a
    /// field the Mac can check since the refusal. The answer can take seconds,
    /// so it only sends the draft that was confirmed.
    private func typeUnchecked() {
        if reviewed.path == .lost, canType, !voice.draft.contains(where: \.isNewline) {
            sendUnchecked(returnKey: false)
            return
        }
        let text = voice.draft
        reviewed.findTarget(accept: false, beforeUnchecked: true) { found in
            guard found == .refused(.unsupported), voice.draft == text, canType,
                  !voice.draft.contains(where: \.isNewline) else { return }
            sendUnchecked(returnKey: false)
        }
    }

    /// Only drafts that used dictation, and only once they may have been typed.
    private func remember(_ text: String) {
        if voice.usedVoice { history.record(text) }
    }
}
#endif
