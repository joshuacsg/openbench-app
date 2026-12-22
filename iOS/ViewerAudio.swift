import AVFAudio
import Foundation
import os

/// Why Mac audio stopped without being asked to. iOS never says that an
/// interruption is a phone call, so no text may claim that one was.
enum AudioStop: String, Codable, CaseIterable, Sendable {
    case interruption, deviceLost, outputChanged, display, stream, picture, background
    case macOutput, permission, unknown

    /// What the system reported. Numbers are the raw values iOS sends.
    enum Event: Equatable, Sendable {
        case interruption(reason: UInt?)
        case routeChange(reason: UInt?)
        case engineChanged(outputMoved: Bool)
        case servicesLost, servicesReset, background
    }

    /// nil for a route change that does not have to stop playback.
    init?(_ event: Event) {
        switch event {
        case .interruption(reason: nil), .interruption(reason: 0): self = .interruption
        case .interruption(reason: 4), .routeChange(reason: 2): self = .deviceLost
        case .interruption, .servicesLost, .servicesReset: self = .unknown
        case .routeChange: return nil
        case .engineChanged(let outputMoved): self = outputMoved ? .outputChanged : .unknown
        case .background: self = .background
        }
    }

    /// The Mac's own report. Anything newer than this app is unknown.
    init(mac reason: String?) {
        switch reason {
        case "output": self = .macOutput
        case "permission": self = .permission
        default: self = .unknown
        }
    }

    var message: String {
        switch self {
        case .interruption: String(localized: "Another app or a call took over audio.")
        case .deviceLost: String(localized: "Your audio device disconnected.")
        case .outputChanged: String(localized: "Your audio output changed.")
        case .display: String(localized: "The Mac display changed.")
        case .stream: String(localized: "The Mac stream restarted.")
        case .picture: String(localized: "The picture stopped.")
        case .background: String(localized: "FastPort was in the background.")
        case .macOutput: String(localized: "The Mac’s audio output changed.")
        case .permission: String(localized: "Check System Audio Recording permission on your Mac.")
        case .unknown: String(localized: "Sound stopped. Reason unknown.")
        }
    }
}

/// Where sound plays, by the names iOS shows.
struct AudioRoute: Equatable, Sendable {
    let name: String
    let speaker: Bool

    init(_ outputs: [(type: String, name: String)] = []) {
        name = outputs.map(\.name).joined(separator: ", ")
        speaker = outputs.contains { $0.type == Self.builtInSpeaker }
    }

    /// Sound someone heard privately must not come out of the speaker unasked.
    func needsPermission(toPlayOn next: AudioRoute) -> Bool { !speaker && !name.isEmpty && next.speaker }

#if os(iOS)
    static let builtInSpeaker = AVAudioSession.Port.builtInSpeaker.rawValue
    static var current: AudioRoute {
        AudioRoute(AVAudioSession.sharedInstance().currentRoute.outputs.map { ($0.portType.rawValue, $0.portName) })
    }
#else
    static let builtInSpeaker = "Speaker"
#endif
}

/// Follows the output while the engine runs. iOS reports a new output and the
/// engine that stopped because of it separately, in either order.
struct AudioRouteLog {
    /// Where sound last played. Losing headphones moves the live route to the
    /// speaker before the notice arrives, so this never steps down to it.
    private(set) var heard = AudioRoute()
    private var live = AudioRoute()
    private var moved: ContinuousClock.Instant?

    mutating func engineStarted(on route: AudioRoute) {
        live = route
        moved = nil
    }

    mutating func listening(on route: AudioRoute) { heard = route }

    mutating func note(_ route: AudioRoute, at time: ContinuousClock.Instant) {
        if route != live {
            live = route
            moved = time
        }
        if !heard.needsPermission(toPlayOn: route) { heard = route }
    }

    /// Whether the output moved shortly before the engine stopped, or since.
    func outputMoved(around stop: ContinuousClock.Instant, now route: AudioRoute) -> Bool {
        route != live || moved.map { $0 >= stop - .seconds(1) } ?? false
    }
}

/// What the card needs to bring the sound back. Kept in memory only.
struct ListeningResume: Equatable {
    let reason: AudioStop
    let hadMicrophone: Bool
    let route: AudioRoute
}

enum ListeningRefusal: Error { case speaker, inUse, recording }

#if os(iOS)
import UIKit

/// Owns the viewer audio session while either direction is active. Coordinate
/// with local dictation and call stop() when the paired connection ends.
@MainActor
final class ViewerAudio {
    /// Both directions have stopped. Never restart the mic automatically.
    var onInterruption: (@MainActor (AudioStop) -> Void)?

    private var routes = AudioRouteLog()
    var lastRoute: AudioRoute { routes.heard }
    var route: AudioRoute { .current }

    private let lifetime = AudioLifetime()
    private var listening = false
    private var microphone: (@MainActor (Data) -> Void)?
    private var request: UUID?
    private var graphID = UUID()
    private var playback: ViewerPlayback?

    init() {}

    func startListening(avoidingSpeaker: Bool = false) throws {
        try requireForeground()
        guard !listening else { return }
        if microphone == nil { try configure(mic: nil, avoidingSpeaker: avoidingSpeaker) }
        else if avoidingSpeaker, AudioRoute.current.speaker { throw ListeningRefusal.speaker }
        listening = true
        routes.listening(on: .current)
    }

    func play(_ data: Data) {
        guard listening else { return }
        playback?.enqueue(data)
    }

    func stopListening() {
        listening = false
        playback?.flush()
        if microphone == nil { closeGraph() }
    }

    func startMicrophone(output: @escaping @MainActor (Data) -> Void) async throws {
        try requireForeground()
        try Task.checkCancellation()
        if microphone != nil {
            microphone = output
            return
        }
        let token = UUID()
        request = token
        observeSession()
        defer {
            if request == token { request = nil }
            if request == nil && lifetime.engine == nil { lifetime.removeObservers() }
        }
        let granted = await AVAudioApplication.requestRecordPermission()
        guard request == token else { throw CancellationError() }
        try Task.checkCancellation()
        try requireForeground()
        guard granted else {
            throw ViewerAudioError(String(localized: "Allow microphone access in Settings to send voice to your Mac."))
        }
        do {
            try configure(mic: output)
        } catch {
            restoreListening()
            throw error
        }
    }

    func stopMicrophone() {
        request = nil
        if microphone != nil {
            closeGraph()
            restoreListening()
        } else if !listening {
            closeGraph()
        }
    }

    func stop() {
        request = nil
        listening = false
        closeGraph()
    }

    private func restoreListening() {
        guard listening else { return }
        do { try configure(mic: nil) }
        catch { interrupt(.unknown) }
    }

    private func requireForeground() throws {
        guard UIApplication.shared.applicationState == .active else {
            throw ViewerAudioError(String(localized: "Return to the viewer to start audio."))
        }
    }

    private func observeSession() {
        guard lifetime.observers.isEmpty else { return }
        let token = graphID
        // UIKit posts this on the main thread. Tear down before returning from
        // the notification, even if the process is suspended immediately.
        let background = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.graphID == token else { return }
                self.interrupt(.background)
            }
        }
        lifetime.observers.append(background)
        let names: [Notification.Name] = [
            AVAudioSession.interruptionNotification,
            AVAudioSession.mediaServicesWereLostNotification,
            AVAudioSession.mediaServicesWereResetNotification,
            AVAudioSession.routeChangeNotification
        ]
        for name in names {
            let observer = NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) {
                [weak self] note in
                if name == AVAudioSession.interruptionNotification,
                   note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.ended.rawValue {
                    return
                }
                let event: AudioStop.Event = switch name {
                case AVAudioSession.interruptionNotification:
                    .interruption(reason: note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt)
                case AVAudioSession.routeChangeNotification:
                    .routeChange(reason: note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                case AVAudioSession.mediaServicesWereLostNotification: .servicesLost
                default: .servicesReset
                }
                Task { @MainActor in
                    guard let self, self.graphID == token else { return }
                    if let reason = AudioStop(event) { self.interrupt(reason) } else { self.routes.note(.current, at: .now) }
                }
            }
            lifetime.observers.append(observer)
        }
    }

    private func configure(mic: (@MainActor (Data) -> Void)?, avoidingSpeaker: Bool = false) throws {
        closeGraph()
        let token = graphID
        let session = AVAudioSession.sharedInstance()
        do {
            if mic != nil {
                try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker])
            } else {
                try session.setCategory(.playback, mode: .default)
            }
            try? session.setPreferredIOBufferDuration(0.01)
            do { try session.setActive(true) } catch {
                let codes: [AVAudioSession.ErrorCode] = [.cannotInterruptOthers, .insufficientPriority]
                throw codes.contains { $0.rawValue == (error as NSError).code } ? ListeningRefusal.inUse : error
            }
            lifetime.active = true
            // Activation can move the route. Look once more before any sound.
            if avoidingSpeaker, AudioRoute.current.speaker { throw ListeningRefusal.speaker }
            routes.engineStarted(on: .current)
            let engine = AVAudioEngine()
            lifetime.engine = engine

            if let mic {
                guard session.isInputAvailable else { throw ViewerAudioError(String(localized: "No microphone is available.")) }
                let input = engine.inputNode
                try input.setVoiceProcessingEnabled(true)
                let format = input.outputFormat(forBus: 0)
                let encoder = try ViewerMicrophone(format: format) { [weak self] result in
                    guard let self, self.graphID == token else { return }
                    switch result {
                    case .success(let packet):
                        guard UIApplication.shared.applicationState != .background else {
                            self.interrupt(.background)
                            return
                        }
                        self.microphone?(packet)
                    case .failure:
                        self.interrupt(.unknown)
                    }
                }
                let sink = encoder.makeSink()
                engine.attach(sink)
                engine.connect(input, to: sink, format: format)
                microphone = mic
            }

            // Keep the echo reference in the same engine even in mic-only mode.
            let hardware = engine.outputNode.outputFormat(forBus: 0)
            guard hardware.sampleRate > 0, hardware.channelCount > 0,
                  let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1) else {
                throw ViewerAudioError(String(localized: "No audio output is available."))
            }
            let playback = ViewerPlayback()
            self.playback = playback
            let source = playback.makeSource(format: format)
            engine.attach(source)
            engine.connect(source, to: engine.mainMixerNode, format: format)
            observeSession()
            let observer = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.graphID == token else { return }
                    // The engine has stopped itself. Lost headphones report
                    // both this and their own reason, in either order, so
                    // stay silent for a moment and let the better one win.
                    self.lifetime.engine?.stop()
                    let stopped = ContinuousClock.now
                    try? await Task.sleep(for: .milliseconds(300))
                    guard self.graphID == token else { return }
                    let moved = self.routes.outputMoved(around: stopped, now: .current)
                    self.interrupt(AudioStop(.engineChanged(outputMoved: moved)) ?? .unknown)
                }
            }
            lifetime.observers.append(observer)
            try engine.start()
        } catch {
            closeGraph()
            throw error
        }
    }

    private func interrupt(_ reason: AudioStop) {
        stop()
        onInterruption?(reason)
    }

    private func closeGraph() {
        graphID = UUID()
        microphone = nil
        playback = nil
        lifetime.close()
        if request != nil { observeSession() }
    }
}

private final class AudioLifetime {
    var engine: AVAudioEngine?
    var active = false
    var observers: [NSObjectProtocol] = []

    func removeObservers() {
        for token in observers { NotificationCenter.default.removeObserver(token) }
        observers.removeAll()
    }

    func close() {
        removeObservers()
        engine?.stop()
        engine = nil
        if active {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            active = false
        }
    }

    deinit { close() }
}
#endif

private struct ViewerAudioError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// Single producer and consumer. Audio callbacks only try the lock, never wait
/// for the main thread. Overrun keeps the newest samples, underrun emits silence.
private final class ViewerSamples: @unchecked Sendable {
    private struct Cursor {
        var head = 0
        var count = 0
    }
    private let cursor = OSAllocatedUnfairLock(initialState: Cursor())
    private let storage: UnsafeMutablePointer<Float>
    private let capacity: Int

    init(capacity: Int) {
        self.capacity = capacity
        storage = .allocate(capacity: capacity)
    }

    deinit { storage.deallocate() }

    func clear() {
        cursor.withLock { $0 = Cursor() }
    }

    func write(_ samples: UnsafePointer<Float>, count: Int) {
        cursor.withLockIfAvailableUnchecked { state in
            let n = min(capacity, count)
            let start = samples + (count - n)
            let tail = (state.head + state.count) % capacity
            let first = min(n, capacity - tail)
            (storage + tail).update(from: start, count: first)
            storage.update(from: start + first, count: n - first)
            if state.count + n > capacity { state.head = (tail + n) % capacity }
            state.count = min(capacity, state.count + n)
        }
    }

    func read(_ output: UnsafeMutablePointer<Float>, count: Int) -> Int {
        cursor.withLockIfAvailableUnchecked { state in
            let n = min(count, state.count)
            let first = min(capacity - state.head, n)
            output.update(from: storage + state.head, count: first)
            (output + first).update(from: storage, count: n - first)
            state.head = (state.head + n) % capacity
            state.count -= n
            return n
        } ?? 0
    }
}

final class ViewerPlayback: Sendable {
    private let samples = ViewerSamples(capacity: 2880) // 120 ms including jitter

    func flush() { samples.clear() }

    func enqueue(_ packet: Data) {
        guard !packet.isEmpty, packet.count <= 4800, packet.count.isMultiple(of: 2) else { return }
        let count = packet.count / 2
        packet.withUnsafeBytes { bytes in
            withUnsafeTemporaryAllocation(of: Float.self, capacity: count) { decoded in
                for index in 0..<count {
                    let value = bytes.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)
                    decoded[index] = Float(Int16(littleEndian: value)) / 32768
                }
                samples.write(decoded.baseAddress!, count: count)
            }
        }
    }

    func render(_ output: UnsafeMutablePointer<Float>, count: Int) -> Bool {
        let copied = samples.read(output, count: count)
        (output + copied).update(repeating: 0, count: count - copied)
        return copied == 0
    }

    func makeSource(format: AVAudioFormat) -> AVAudioSourceNode {
        AVAudioSourceNode(format: format) { [self] silent, _, frames, list in
            let buffer = list.pointee.mBuffers
            guard list.pointee.mNumberBuffers == 1, buffer.mNumberChannels == 1,
                  buffer.mDataByteSize >= frames * 4, let data = buffer.mData else { return kAudio_ParamError }
            silent.pointee = ObjCBool(render(data.assumingMemoryBound(to: Float.self), count: Int(frames)))
            return noErr
        }
    }
}

/// AVAudioSinkNode receives processed microphone input only. Conversion runs
/// on the main queue after coalescing IO quanta, never on the render thread.
final class ViewerMicrophone: @unchecked Sendable {
    private let samples: ViewerSamples
    private let ready = DispatchSource.makeUserDataAddSource(queue: .main)
    private let converter: AVAudioConverter
    private let input: AVAudioPCMBuffer
    private let pcm: AVAudioPCMBuffer
    private var supplied = false

    @MainActor
    init(format: AVAudioFormat, output: @escaping @MainActor (Result<Data, Error>) -> Void) throws {
        guard (8_000...192_000).contains(format.sampleRate), format.channelCount > 0,
              format.commonFormat == .pcmFormatFloat32, !format.isInterleaved,
              let mono = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 1),
              let wire = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000,
                                       channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: mono, to: wire),
              let input = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(format.sampleRate / 10)),
              let pcm = AVAudioPCMBuffer(pcmFormat: wire, frameCapacity: 2400) else {
            throw ViewerAudioError(String(localized: "This microphone format isn’t supported."))
        }
        self.converter = converter
        self.input = input
        self.pcm = pcm
        samples = ViewerSamples(capacity: Int(input.frameCapacity))
        ready.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                do {
                    if let packet = try self.drain() { output(.success(packet)) }
                } catch { output(.failure(error)) }
            }
        }
        ready.activate()
    }

    deinit { ready.cancel() }

    func makeSink() -> AVAudioSinkNode {
        AVAudioSinkNode { [self] _, frames, list in
            let buffer = list.pointee.mBuffers
            guard buffer.mNumberChannels == 1, buffer.mDataByteSize >= frames * 4,
                  let data = buffer.mData else { return kAudio_ParamError }
            receive(data.assumingMemoryBound(to: Float.self), count: Int(frames))
            return noErr
        }
    }

    func receive(_ data: UnsafePointer<Float>, count: Int) {
        samples.write(data, count: count)
        ready.add(data: 1)
    }

    @MainActor
    func drain() throws -> Data? {
        let count = samples.read(input.floatChannelData![0], count: Int(input.frameCapacity))
        guard count > 0 else { return nil }
        input.frameLength = AVAudioFrameCount(count)
        pcm.frameLength = 0
        supplied = false
        var error: NSError?
        let status = converter.convert(to: pcm, error: &error) { [self] _, status in
            guard !supplied else {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return input
        }
        if let error { throw error }
        guard status != .error else { throw ViewerAudioError(String(localized: "Microphone conversion failed.")) }
        guard pcm.frameLength > 0 else { return nil }
        return Data(bytes: pcm.int16ChannelData![0], count: Int(pcm.frameLength) * 2)
    }
}
