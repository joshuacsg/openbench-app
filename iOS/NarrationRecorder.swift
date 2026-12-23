import AVFoundation
import SwiftUI
import UIKit

/// Where narration comes from. Injected, so nothing but a real recording on a
/// real device ever opens a microphone.
@MainActor
protocol NarrationInput: AnyObject {
    /// Ask for permission and take the audio session. Returns the format the
    /// buffers will have.
    func prepare() async throws -> AVAudioFormat
    func start(_ deliver: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws
    func stop()
    /// The input ended by itself. A recording never restarts on its own.
    var onEnd: ((NarrationRecorder.Ending) -> Void)? { get set }
}

/// One recorder for the app, not for a stream. Losing the video, changing
/// display or closing the session leaves a recording alone.
@MainActor
final class NarrationRecorder: ObservableObject {
    static let shared: NarrationRecorder = {
        #if targetEnvironment(simulator)
        // The simulator would open the Mac's own microphone.
        let input = ClickTrackInput()
        #else
        let input = MicrophoneInput()
        #endif
        return NarrationRecorder(input: input, directory: URL.applicationSupportDirectory
            .appending(path: "Narration", directoryHint: .isDirectory))
    }()

    enum Phase: Equatable { case idle, starting, recording, review(NarrationTake) }

    enum Ending: Equatable, Sendable {
        case person, interrupted, background, route, limit, space, failed
        case locked
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var takes: [NarrationTake] = []
    @Published private(set) var elapsed = 0
    @Published private(set) var level: Float = 0
    @Published private(set) var notice: String?
    @Published private(set) var deniedMicrophone = false
    @Published private(set) var playing: URL?
    @Published var showsPanel = false

    private let input: any NarrationInput
    private let directory: URL
    private let desk: AudioDesk
    private var pipeline: NarrationPipeline?
    private var file: URL?
    private var meter: Task<Void, Never>?
    private var background: NSObjectProtocol?
    private var attempt = 0
    private let player = TakePlayer()

    init(input: any NarrationInput, directory: URL, desk: AudioDesk? = nil) {
        self.input = input
        self.directory = directory
        self.desk = desk ?? .shared
        input.onEnd = { [weak self] in self?.stop($0) }
        player.onStop = { [weak self] in self?.playbackStopped() }
        // UIKit posts this on the main thread. Close the file before returning,
        // because the app may be suspended at once.
        background = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stop(.background)
                self?.stopPlaying()
            }
        }
        refresh()
    }

    var isRecording: Bool { phase == .recording }
    var isOnScreen: Bool { showsPanel || phase != .idle }

    private var freeSpace: Int64 { Self.freeSpace(at: directory) }
    private nonisolated static func freeSpace(at url: URL) -> Int64 {
        // Ask the parent. The folder itself may not exist yet.
        let values = try? url.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? 0
    }

    // MARK: - Recording

    func start() {
        guard phase == .idle else { return }
        stopPlaying()
        notice = nil
        deniedMicrophone = false
        guard desk.canStart(.narration) else {
            notice = desk.active.contains(.dictation)
                ? String(localized: "Finish dictating before you record.")
                : String(localized: "Turn off the Mac microphone to record.")
            return
        }
        guard freeSpace >= 200_000_000 else {
            notice = String(localized: "Free up at least 200 MB on this device to record.")
            return
        }
        let hadMacAudio = desk.active.contains(.listening)
        guard desk.claim(.narration, by: self, stop: {}) else { return }
        phase = .starting
        attempt += 1
        let current = attempt
        Task {
            do {
                let format = try await input.prepare()
                // The permission prompt can outlast this attempt.
                guard current == attempt, phase == .starting else { return releaseUnused() }
                guard UIApplication.shared.applicationState == .active else { throw CancellationError() }
                try NarrationWriter.makeFolder(directory)
                let url = directory.appending(path: "\(UUID().uuidString).caf")
                file = url
                let folder = directory
                let pipeline = try NarrationPipeline(writer: NarrationWriter(url: url), format: format,
                                                     freeSpace: { Self.freeSpace(at: folder) }) { [weak self] failure in
                    Task { @MainActor in self?.pipelineFailed(failure) }
                }
                self.pipeline = pipeline
                try input.start { pipeline.receive($0) }
                elapsed = 0
                level = 0
                phase = .recording
                if hadMacAudio { notice = String(localized: "Mac audio is off while recording, so it isn’t picked up.") }
                UIApplication.shared.isIdleTimerDisabled = true
                watchLevel()
            } catch {
                guard current == attempt, phase == .starting else { return releaseUnused() }
                abandon()
                if error is MicrophoneInput.Denied {
                    deniedMicrophone = true
                    notice = String(localized: "Allow microphone access in Settings to record narration.")
                } else if !(error is CancellationError) {
                    notice = String(localized: "Couldn’t start the microphone. Check your audio input and try again.")
                }
            }
        }
    }

    /// An abandoned attempt can still take the audio session once its prompt is
    /// answered. Give it back, unless a newer attempt is using it.
    private func releaseUnused() {
        if phase != .starting, phase != .recording { input.stop() }
    }

    private func abandon() {
        input.stop()
        _ = try? pipeline?.finish()
        pipeline = nil
        if let file { try? FileManager.default.removeItem(at: file) }
        file = nil
        desk.release(.narration, by: self)
        phase = .idle
    }

    private func pipelineFailed(_ failure: NarrationPipeline.Failure) {
        switch failure {
        case .limit: stop(.limit)
        case .space: stop(.space)
        case .overflow, .format, .write: stop(.failed)
        }
    }

    func stop(_ ending: Ending = .person) {
        if phase == .starting { abandon() }
        guard phase == .recording, let pipeline, let file else { return }
        input.stop()
        meter?.cancel()
        UIApplication.shared.isIdleTimerDisabled = false
        // Everything the microphone delivered is written before this returns.
        // A failure here or just before must not pass for a normal stop.
        var ending = ending
        do { _ = try pipeline.finish() } catch { ending = .failed }
        if ending == .person, let failure = pipeline.read().failure {
            ending = failure == .limit ? .limit : failure == .space ? .space : .failed
        }
        self.pipeline = nil
        self.file = nil
        desk.release(.narration, by: self)
        level = 0
        refresh()
        guard let take = NarrationTake(url: file) else {
            try? FileManager.default.removeItem(at: file)
            phase = .idle
            notice = String(localized: "Nothing was recorded.")
            announce(notice)
            return
        }
        phase = .review(take)
        let time = Self.clock(Int(take.duration))
        notice = switch ending {
        case .person: nil
        case .interrupted: String(localized: "Stopped by another app at \(time).")
        case .background: String(localized: "Stopped at \(time) because FastPort left the screen.")
        case .locked: String(localized: "Stopped at \(time) because the viewer was locked.")
        case .route: String(localized: "Stopped at \(time) because the audio input changed.")
        case .limit: String(localized: "Stopped at the 60 minute limit.")
        case .space: String(localized: "Stopped at \(time) because this device is almost full.")
        case .failed: String(localized: "Recording failed. The first \(time) were saved.")
        }
        announce(notice ?? String(localized: "Recording stopped. \(time) saved on this device."))
    }

    private func watchLevel() {
        meter = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, !Task.isCancelled, let progress = self.pipeline?.read() else { return }
                // -50 dB to 0 dB across the meter.
                let decibels = 20 * log10(max(progress.peak, 0.000_01))
                self.level = min(1, max(0, (decibels + 50) / 50))
                let seconds = progress.written / NarrationWriter.sampleRate
                if seconds != self.elapsed { self.elapsed = seconds }
            }
        }
    }

    // MARK: - Takes

    func refresh() {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.creationDateKey])) ?? []
        takes = files.filter { $0.pathExtension == "caf" && $0.lastPathComponent != file?.lastPathComponent }.compactMap(NarrationTake.init)
            .sorted { $0.date > $1.date }
    }

    func keep() {
        stopPlaying()
        notice = nil
        phase = .idle
        refresh()
    }

    func delete(_ take: NarrationTake) {
        if playing == take.url { stopPlaying() }
        try? FileManager.default.removeItem(at: take.url)
        if phase == .review(take) {
            phase = .idle
            notice = nil
        }
        refresh()
    }

    func togglePlayback(_ take: NarrationTake) {
        if playing == take.url { return stopPlaying() }
        stopPlaying()
        guard desk.claim(.review, by: self, stop: { [weak self] in self?.stopPlaying() }) else {
            notice = String(localized: "Turn off the Mac microphone to play this take.")
            return
        }
        guard player.play(take.url) else {
            desk.release(.review, by: self)
            notice = String(localized: "Couldn’t start audio playback.")
            return
        }
        playing = take.url
    }

    func stopPlaying() {
        guard playing != nil else { return }
        player.stop()
        playbackStopped()
    }

    private func playbackStopped() {
        playing = nil
        desk.release(.review, by: self)
    }

    func close() {
        guard phase == .idle else { return }
        stopPlaying()
        notice = nil
        deniedMicrophone = false
        showsPanel = false
    }

    private func announce(_ text: String?) {
        guard let text else { return }
        UIAccessibility.post(notification: .announcement, argument: text)
    }

    nonisolated static func clock(_ seconds: Int) -> String {
        Duration.seconds(seconds).formatted(.time(pattern: .minuteSecond))
    }
}

/// AVAudioPlayer with its own short-lived session.
@MainActor
private final class TakePlayer: NSObject, AVAudioPlayerDelegate {
    var onStop: (() -> Void)?
    private var player: AVAudioPlayer?

    func play(_ url: URL) -> Bool {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback)
            try AVAudioSession.sharedInstance().setActive(true)
            let next = try AVAudioPlayer(contentsOf: url)
            next.delegate = self
            guard next.play() else { return false }
            player = next
            return true
        } catch { return false }
    }

    func stop() {
        player?.stop()
        player = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            guard self.player != nil else { return }
            self.stop()
            self.onStop?()
        }
    }
}

/// The device microphone. Owns the audio session only while recording.
@MainActor
final class MicrophoneInput: NarrationInput {
    struct Denied: Error {}

    var onEnd: ((NarrationRecorder.Ending) -> Void)?
    private var engine: AVAudioEngine?
    private var observers: [NSObjectProtocol] = []

    func prepare() async throws -> AVAudioFormat {
        guard await AVAudioApplication.requestRecordPermission() else { throw Denied() }
        try Task.checkCancellation()
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .default)
        try? session.setPreferredSampleRate(Double(NarrationWriter.sampleRate))
        try session.setActive(true)
        let engine = AVAudioEngine()
        self.engine = engine
        let format = engine.inputNode.outputFormat(forBus: 0)
        guard session.isInputAvailable, format.sampleRate > 0, format.channelCount > 0 else {
            throw CocoaError(.featureUnsupported)
        }
        return format
    }

    func start(_ deliver: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws {
        guard let engine else { throw CocoaError(.featureUnsupported) }
        Self.tap(engine.inputNode, deliver)
        engine.prepare()
        try engine.start()
        observe(engine)
    }

    /// Outside the main actor, because taps run on an audio thread.
    private nonisolated static func tap(_ node: AVAudioInputNode, _ deliver: @escaping @Sendable (AVAudioPCMBuffer) -> Void) {
        node.installTap(onBus: 0, bufferSize: 4_800, format: node.outputFormat(forBus: 0)) { buffer, _ in deliver(buffer) }
    }

    func stop() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func observe(_ engine: AVAudioEngine) {
        func watch(_ name: Notification.Name, _ object: Any? = nil, _ ending: @escaping @Sendable (Notification) -> NarrationRecorder.Ending?) {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) { [weak self] note in
                guard let ending = ending(note) else { return }
                Task { @MainActor in self?.onEnd?(ending) }
            })
        }
        watch(AVAudioSession.interruptionNotification) { note in
            note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue
                ? .interrupted : nil
        }
        watch(AVAudioSession.mediaServicesWereLostNotification) { _ in .interrupted }
        watch(AVAudioSession.mediaServicesWereResetNotification) { _ in .interrupted }
        watch(.AVAudioEngineConfigurationChange, engine) { _ in .route }
        watch(AVAudioSession.routeChangeNotification) { note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init)
            return reason == .oldDeviceUnavailable || reason == .newDeviceAvailable ? .route : nil
        }
    }
}

#if targetEnvironment(simulator)
/// A click every second and a quiet tone, so the recorder can be tried
/// without a microphone.
@MainActor
final class ClickTrackInput: NarrationInput {
    var onEnd: ((NarrationRecorder.Ending) -> Void)?
    private var timer: DispatchSourceTimer?

    func prepare() async throws -> AVAudioFormat {
        AVAudioFormat(standardFormatWithSampleRate: Double(NarrationWriter.sampleRate), channels: 1)!
    }

    func start(_ deliver: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "fastport.click-track"))
        timer.schedule(deadline: .now(), repeating: .milliseconds(100))
        Self.run(timer, deliver)
        self.timer = timer
    }

    private nonisolated static func run(_ timer: DispatchSourceTimer, _ deliver: @escaping @Sendable (AVAudioPCMBuffer) -> Void) {
        let started = DispatchTime.now()
        nonisolated(unsafe) var sent = 0
        timer.setEventHandler {
            let rate = NarrationWriter.sampleRate
            let due = Int((DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000 * UInt64(rate) / 1_000_000)
            let count = min(due - sent, rate)
            guard count > 0, let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else { return }
            buffer.frameLength = AVAudioFrameCount(count)
            for frame in 0..<count {
                let index = sent + frame
                buffer.floatChannelData![0][frame] = index % rate < 48 ? 0.8 : 0.05 * sin(Float(index % 480) / 480 * 2 * .pi)
            }
            sent += count
            deliver(buffer)
        }
        timer.activate()
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }
}
#endif
