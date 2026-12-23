// Run via Scripts/test-audio.sh. The real recorder with a pretend microphone:
// no audio device, session or permission prompt.
import AVFAudio
import Foundation

@MainActor
final class UIApplication {
    enum State { case active, background }
    static let shared = UIApplication()
    nonisolated static let didEnterBackgroundNotification = Notification.Name("test.background")
    var applicationState = State.active
    var isIdleTimerDisabled = false
}

@MainActor
enum UIAccessibility {
    enum Notification { case announcement }
    static func post(notification: Notification, argument: String) {}
}

@MainActor
final class TakePlayer {
    var onStop: (() -> Void)?
    func play(_ url: URL) -> Bool { false }
    func stop() {}
}

/// `held` stands for the audio session, which only `prepare` takes and only
/// `stop` gives back.
@MainActor
final class MicrophoneInput: NarrationInput {
    struct Denied: Error {}
    var onEnd: ((NarrationRecorder.Ending) -> Void)?
    private(set) var held = false
    private(set) var started = 0
    private var prompts: [CheckedContinuation<Void, Never>] = []
    var failsAfterTaking = false
    var waiting: Int { prompts.count }

    func answerFirst() { prompts.removeFirst().resume() }

    func prepare() async throws -> AVAudioFormat {
        await withCheckedContinuation { prompts.append($0) }
        held = true
        if failsAfterTaking { throw CocoaError(.featureUnsupported) }
        return AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    }

    func start(_ deliver: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws { started += 1 }
    func stop() { held = false }
}

@main
@MainActor
private enum NarrationRecorderOffline {
    static func settle() async { for _ in 0..<20 { try? await Task.sleep(for: .milliseconds(5)) } }

    static func main() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "narration-recorder-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = MicrophoneInput()
        let desk = AudioDesk()
        let recorder = NarrationRecorder(input: input, directory: folder, desk: desk)

        // Home while the permission prompt is up, then Allow.
        for fails in [false, true] {
            input.failsAfterTaking = fails
            recorder.start()
            await settle()
            precondition(input.waiting == 1 && recorder.phase == .starting)
            NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            precondition(recorder.phase == .idle && !desk.active.contains(.narration))
            input.answerFirst()
            await settle()
            precondition(!input.held, "an abandoned attempt kept the audio session (fails: \(fails))")
            precondition(recorder.phase == .idle && input.started == 0)
        }
        input.failsAfterTaking = false

        // The late answer of an abandoned attempt leaves a newer recording alone.
        recorder.start()
        await settle()
        recorder.stop()
        recorder.start()
        await settle()
        precondition(input.waiting == 2 && recorder.phase == .starting)
        input.answerFirst()
        await settle()
        precondition(input.held && recorder.phase == .starting, "the old attempt ended the new one")
        input.answerFirst()
        await settle()
        precondition(recorder.phase == .recording && input.started == 1 && input.held)

        let values = try folder.resourceValues(forKeys: [.isExcludedFromBackupKey])
        precondition(values.isExcludedFromBackup == true, "recordings would leave in a backup")
        recorder.stop()
        precondition(!input.held && !desk.active.contains(.narration))
        print("Narration recorder passed (abandoned attempts, backup exclusion)")
    }
}
