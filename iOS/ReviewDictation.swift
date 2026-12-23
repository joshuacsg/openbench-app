import Combine
import Foundation

/// Where dictated words come from. All of it stays on this device.
@MainActor
protocol DictationSource: AnyObject {
    /// Recognition for this language runs on this device right now.
    func canRecognize(_ locale: String) -> Bool
    func requestPermission() async -> Bool
    /// Starts a phrase, and the microphone if it isn't on yet. `flowing` says
    /// that sound is reaching this phrase.
    func begin(_ locale: String, flowing: @escaping @MainActor () -> Void,
               result: @escaping @MainActor (DictationResult) -> Void) throws
    /// Ends the phrase and leaves the microphone on. Its last words still arrive.
    func finishPhrase()
    /// Turns everything off at once and drops what is still to come.
    func stop()
}

enum DictationResult: Equatable { case partial(String), final(String), failed }
enum DictationError: Error { case unavailable }

/// Deliberately local. No partial transcript or audio is forwarded to the Mac.
@MainActor
final class ReviewDictation: ObservableObject {
    /// A delayed send belongs to one edit, even if Undo restores those bytes
    /// before the next view update. Swift string equality normalizes Unicode.
    @Published var draft = "" {
        didSet { if !oldValue.utf8.elementsEqual(draft.utf8) { draftRevision &+= 1 } }
    }
    private(set) var draftRevision: UInt64 = 0
    @Published private(set) var requesting = false
    @Published private(set) var warning: String?
    @Published private(set) var usedVoice = false
    /// Languages that turned out not to run on this device.
    @Published private(set) var unavailable: Set<String> = []
    @Published private var segments = DictationSegments()

    private let source: any DictationSource
    private let patience: Duration
    private var attempt = UUID()
    private var waiting: Task<Void, Never>?

    init(source: any DictationSource, patience: Duration = .seconds(1)) {
        (self.source, self.patience) = (source, patience)
    }

    /// Dictation is on, including the gap between two languages.
    var listening: Bool { segments.phase != .idle }
    var switching: Bool { segments.switching }
    /// Sound is reaching the recognizer.
    var hearing: Bool { segments.phase == .listening }
    var locale: String { segments.locale }

    /// Only after the person picked the language or started dictating. Nothing
    /// is downloaded for it.
    func check(_ locale: String) {
        if source.canRecognize(locale) { unavailable.remove(locale) } else { unavailable.insert(locale) }
    }

    func start(locale: String) async {
        guard !requesting && !listening else { return }
        warning = nil
        guard source.canRecognize(locale) else {
            warning = String(localized: "On-device dictation is unavailable for this language. Try another language or type your draft.")
            return
        }
        let current = UUID()
        attempt = current
        requesting = true
        let allowed = await source.requestPermission()
        guard attempt == current else { return }
        requesting = false
        guard allowed else {
            warning = String(localized: "Allow Microphone and Speech Recognition in Settings to dictate.")
            return
        }
        guard !Task.isCancelled else { return }
        apply(.start(locale: locale, draft: draft))
        beginPhrase()
    }

    /// Ignored until the current change has finished.
    func switchLanguage(to locale: String) {
        guard apply(.switchLocale(locale)) else { return }
        let generation = segments.generation
        source.finishPhrase()
        waiting = Task { [weak self, patience] in
            do { try await Task.sleep(for: patience) } catch { return }
            self?.advance(.timeout(generation))
        }
    }

    func stop() {
        attempt = UUID()
        requesting = false
        waiting?.cancel()
        source.stop()
        apply(.stop)
    }

    private func beginPhrase() {
        let generation = segments.generation
        do {
            try source.begin(segments.locale, flowing: { [weak self] in self?.apply(.flowing(generation)) },
                             result: { [weak self] result in self?.receive(result, generation) })
        } catch {
            let stopped = segments.switching || error is DictationError
            stop()
            warning = stopped ? String(localized: "Dictation stopped. Review your draft or try again.")
                : String(localized: "Couldn’t start the microphone. Check your audio input and try again.")
        }
    }

    private func receive(_ result: DictationResult, _ generation: Int) {
        switch result {
        case .partial(let text): apply(.partial(generation, text))
        case .final(let text): advance(.final(generation, text))
        case .failed:
            // Without a word in it, a finished phrase ends in an error too.
            let expected = segments.finishing
            if advance(.failed(generation)), !expected {
                warning = String(localized: "Dictation stopped. Review your draft or try again.")
            }
        }
    }

    /// The phrase is over. Go on in the next language, or turn everything off.
    @discardableResult
    private func advance(_ event: DictationSegments.Event) -> Bool {
        guard apply(event) else { return false }
        waiting?.cancel()
        if segments.phase == .starting { beginPhrase() } else { source.stop() }
        return true
    }

    @discardableResult
    private func apply(_ event: DictationSegments.Event) -> Bool {
        guard segments.apply(event) else { return false }
        let text = segments.draft
        if text != draft {
            draft = text
            usedVoice = true
        }
        return true
    }
}

#if os(iOS)
import AVFoundation
import Speech

extension ReviewDictation {
    convenience init() { self.init(source: SpeechDictation()) }
}

/// One microphone session, and one recognition request per phrase.
@MainActor
final class SpeechDictation: DictationSource {
    private let audio = AVAudioEngine()
    private var hasTap = false
    private var ownsAudioSession = false
    private var task: SFSpeechRecognitionTask?
    private var request: SFSpeechAudioBufferRecognitionRequest?

    private func recognizer(_ locale: String) -> SFSpeechRecognizer? {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: locale)),
              recognizer.supportsOnDeviceRecognition, recognizer.isAvailable else { return nil }
        return recognizer
    }

    func canRecognize(_ locale: String) -> Bool { recognizer(locale) != nil }

    func requestPermission() async -> Bool {
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in continuation.resume(returning: status) }
        }
        guard status == .authorized else { return false }
        return await AVAudioApplication.requestRecordPermission()
    }

    func begin(_ locale: String, flowing: @escaping @MainActor () -> Void,
               result: @escaping @MainActor (DictationResult) -> Void) throws {
        task?.cancel()
        guard let recognizer = recognizer(locale) else { throw DictationError.unavailable }
        if !ownsAudioSession {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement)
            try session.setActive(true)
            ownsAudioSession = true
        }
        let pending = SFSpeechAudioBufferRecognitionRequest()
        pending.requiresOnDeviceRecognition = true
        pending.shouldReportPartialResults = true
        pending.addsPunctuation = true
        request = pending
        let format = audio.inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw CocoaError(.featureUnsupported) }
        removeTap()
        Self.feed(pending, from: audio.inputNode, format: format) { Task { @MainActor in flowing() } }
        hasTap = true
        if !audio.isRunning {
            audio.prepare()
            try audio.start()
        }
        task = recognizer.recognitionTask(with: pending) { words, error in
            let text = words?.bestTranscription.formattedString ?? ""
            let finished = words?.isFinal == true, failed = error != nil
            Task { @MainActor in
                if !text.isEmpty, !finished { result(.partial(text)) }
                if finished { result(.final(text)) } else if failed { result(.failed) }
            }
        }
    }

    /// Runs on the audio thread, so nothing here may belong to the main actor.
    private nonisolated static func feed(_ request: SFSpeechAudioBufferRecognitionRequest, from input: AVAudioInputNode,
                                         format: AVAudioFormat, flowing: @escaping @Sendable () -> Void) {
        final class First: @unchecked Sendable { var seen = false }
        let first = First()
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
            if !first.seen { first.seen = true; flowing() }
        }
    }

    private func removeTap() {
        guard hasTap else { return }
        audio.inputNode.removeTap(onBus: 0)
        hasTap = false
    }

    func finishPhrase() {
        removeTap()
        request?.endAudio()
    }

    func stop() {
        removeTap()
        audio.stop()
        request?.endAudio()
        task?.cancel()
        task = nil
        request = nil
        if ownsAudioSession {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            ownsAudioSession = false
        }
    }
}
#endif
