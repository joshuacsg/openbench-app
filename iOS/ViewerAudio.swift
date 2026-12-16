import AVFAudio
import Foundation
import os
#if os(iOS)
import UIKit

/// Owns the viewer audio session while either direction is active. Coordinate
/// with local dictation and call stop() when the paired connection ends.
@MainActor
final class ViewerAudio {
    /// Both directions have stopped. Never restart the mic automatically.
    var onInterruption: (@MainActor (Error) -> Void)?

    private let lifetime = AudioLifetime()
    private var listening = false
    private var microphone: (@MainActor (Data) -> Void)?
    private var request: UUID?
    private var graphID = UUID()
    private var playback: ViewerPlayback?

    init() {}

    func startListening() throws {
        try requireForeground()
        guard !listening else { return }
        if microphone == nil { try configure(mic: nil) }
        listening = true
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
        catch { interrupt(error) }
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
                self.interrupt(ViewerAudioError(String(localized: "Viewer audio stopped in the background.")))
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
                if name == AVAudioSession.routeChangeNotification {
                    let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                    guard reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
                }
                Task { @MainActor in
                    guard let self, self.graphID == token else { return }
                    self.interrupt(ViewerAudioError(String(localized: "Viewer audio stopped. Start it again when ready.")))
                }
            }
            lifetime.observers.append(observer)
        }
    }

    private func configure(mic: (@MainActor (Data) -> Void)?) throws {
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
            try session.setActive(true)
            lifetime.active = true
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
                            self.interrupt(ViewerAudioError(String(localized: "Microphone stopped in the background.")))
                            return
                        }
                        self.microphone?(packet)
                    case .failure(let error):
                        self.interrupt(error)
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
                    self.interrupt(ViewerAudioError(String(localized: "The audio route changed. Start viewer audio again.")))
                }
            }
            lifetime.observers.append(observer)
            try engine.start()
        } catch {
            closeGraph()
            throw error
        }
    }

    private func interrupt(_ error: Error) {
        stop()
        onInterruption?(error)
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
