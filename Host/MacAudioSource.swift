import AVFAudio
import CoreAudio
import CoreMedia
import ScreenCaptureKit
import os

/// One source per paired session. Stop on disconnect and before switching peers.
/// Only outgoing system audio enters this graph. There is no audio output or mic input.
@MainActor
final class MacAudioSource {
    var onInterruption: (@MainActor (Error) -> Void)?

    private var generation = UUID()
    private var cancelStart: (() -> Void)?
    private let lifetime = CaptureLifetime()

    init() {}

    @available(macOS 14.2, *)
    nonisolated static func tapDescription(quiet: Bool) -> CATapDescription {
        let description = CATapDescription(monoGlobalTapButExcludeProcesses: [])
        description.name = "Remote system audio"
        description.isPrivate = true
        description.muteBehavior = quiet ? .mutedWhenTapped : .unmuted
        return description
    }

    func start(quiet: Bool, output: @escaping @MainActor (Data) -> Void) async throws {
        stop()
        let token = generation
        let deliver: @MainActor (Data) -> Void = { [weak self] data in
            guard let self, self.generation == token, self.lifetime.capture != nil else { return }
            output(data)
        }
        let fail: @MainActor (Error) -> Void = { [weak self] error in
            guard let self, self.generation == token else { return }
            self.stop()
            self.onInterruption?(error)
        }

        do {
            try Task.checkCancellation()
            if #available(macOS 14.2, *) {
                // HAL startup can wait for system audio recording permission.
                // Transfer ownership to the main actor only after setup finishes.
                let pending = Task.detached(priority: .userInitiated) {
                    let tap = SystemAudioTap()
                    try tap.start(quiet: quiet, output: deliver, fail: fail)
                    return tap
                }
                cancelStart = { pending.cancel() }
                let tap = try await withTaskCancellationHandler {
                    try await pending.value
                } onCancel: {
                    pending.cancel()
                }
                guard generation == token else {
                    tap.stop()
                    throw CancellationError()
                }
                cancelStart = nil
                lifetime.capture = tap
            } else {
                guard !quiet else {
                    throw MacAudioError("Quiet mode requires macOS 14.2 or later. Turn it off to listen.")
                }
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                try Task.checkCancellation()
                guard generation == token else { throw CancellationError() }
                guard let display = content.displays.first else {
                    throw MacAudioError("System audio capture needs an available display.")
                }
                let legacy = try ScreenAudio(display: display, output: deliver, fail: fail)
                lifetime.capture = legacy
                try await legacy.start()
            }
            guard generation == token else { throw CancellationError() }
            try Task.checkCancellation()
        } catch {
            if generation == token { stop() }
            throw error
        }
    }

    func stop() {
        generation = UUID()
        cancelStart?()
        cancelStart = nil
        lifetime.capture?.stop()
        lifetime.capture = nil
    }
}

private final class CaptureLifetime {
    var capture: MacAudioCapture?
    deinit { capture?.stop() }
}

private protocol MacAudioCapture: AnyObject {
    func stop()
}

/// What is known about a failure. macOS has no public way to ask whether
/// system audio recording is allowed, so `permission` is where to look first.
enum MacAudioStop: String, Codable, Sendable {
    case output, permission, capture

    init(_ error: Error) {
        if let error = error as? MacAudioError { self = error.cause }
        else if (error as? SCStreamError)?.code == .userDeclined { self = .permission }
        else { self = .capture }
    }
}

private struct MacAudioError: LocalizedError {
    let errorDescription: String?
    let cause: MacAudioStop
    init(_ message: String, _ cause: MacAudioStop = .capture) { (errorDescription, self.cause) = (message, cause) }
}

/// Both backends supply native Float32 mono. The producer copies callback-owned
/// memory into a fixed ring. A coalescing source keeps stalled UI queues bounded.
final class MacAudioEncoder: @unchecked Sendable {
    private struct Cursor {
        var read = 0
        var count = 0
        var invalid = false
    }

    private let cursor = OSAllocatedUnfairLock(initialState: Cursor())
    private let samples: UnsafeMutableBufferPointer<Float>
    private let ready = DispatchSource.makeUserDataAddSource(queue: .main)
    private let converter: AVAudioConverter
    private let input: AVAudioPCMBuffer
    private let pcm: AVAudioPCMBuffer
    private var supplied = false

    init(rate: Double, output: @escaping @MainActor (Data) -> Void,
         fail: @escaping @MainActor (Error) -> Void) throws {
        guard (8_000...384_000).contains(rate),
              let source = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let wire = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000,
                                       channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: source, to: wire),
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(rate / 10)),
              let pcm = AVAudioPCMBuffer(pcmFormat: wire, frameCapacity: 2400) else {
            throw MacAudioError("Unsupported system audio sample rate.")
        }
        self.converter = converter
        self.input = input
        self.pcm = pcm
        samples = .allocate(capacity: Int(input.frameCapacity))
        ready.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                do {
                    if let packet = try self.drain() { output(packet) }
                } catch {
                    fail(error)
                }
            }
        }
        ready.activate()
    }

    deinit {
        ready.cancel()
        samples.deallocate()
    }

    func invalidate() {
        cursor.withLock { $0.invalid = true }
        ready.add(data: 1)
    }

    func receive(_ list: UnsafePointer<AudioBufferList>) {
        let buffer = list.pointee.mBuffers
        let bytes = Int(buffer.mDataByteSize)
        guard bytes > 0 else { return }
        let capacity = samples.count
        // Never block the HAL thread. Drop a quantum if the reader is copying.
        if cursor.withLockIfAvailableUnchecked({ state in
            guard list.pointee.mNumberBuffers == 1, buffer.mNumberChannels == 1,
                  bytes % 4 == 0, let data = buffer.mData else {
                state.invalid = true
                return
            }
            let count = min(capacity, bytes / 4)
            let source = data.assumingMemoryBound(to: Float.self) + (bytes / 4 - count)
            let end = (state.read + state.count) % capacity
            let first = min(count, capacity - end)
            samples.baseAddress!.advanced(by: end).update(from: source, count: first)
            samples.baseAddress!.update(from: source + first, count: count - first)
            state.count += count
            if state.count > capacity {
                state.read = (end + count) % capacity
                state.count = capacity
            }
        }) != nil {
            ready.add(data: 1)
        }
    }

    @MainActor
    func drain() throws -> Data? {
        let frames = try cursor.withLock { state in
            guard !state.invalid else {
                throw MacAudioError("System audio format changed. Start listening again.", .output)
            }
            let dst = input.floatChannelData![0]
            let first = min(state.count, samples.count - state.read)
            dst.update(from: samples.baseAddress! + state.read, count: first)
            (dst + first).update(from: samples.baseAddress!, count: state.count - first)
            defer { state = Cursor() }
            return state.count
        }
        guard frames > 0 else { return nil }
        input.frameLength = AVAudioFrameCount(frames)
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
        guard status != .error else { throw MacAudioError("Couldn’t convert system audio.") }
        guard pcm.frameLength > 0 else { return nil }
        // Apple platforms use native little-endian signed PCM.
        return Data(bytes: pcm.int16ChannelData![0], count: Int(pcm.frameLength) * 2)
    }
}

@available(macOS 14.2, *)
private final class SystemAudioTap: MacAudioCapture, @unchecked Sendable {
    private var tap: AudioObjectID = 0
    private var device: AudioObjectID = 0
    private var proc: AudioDeviceIOProcID?
    private var listener: AudioObjectPropertyListenerBlock?
    private var formatAddress = AudioObjectPropertyAddress(
        mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    func start(quiet: Bool, output: @escaping @MainActor (Data) -> Void,
               fail: @escaping @MainActor (Error) -> Void) throws {
        try Task.checkCancellation()
        let description = MacAudioSource.tapDescription(quiet: quiet)
        try check(AudioHardwareCreateProcessTap(description, &tap), "create the system audio tap", .permission)
        try Task.checkCancellation()

        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout.size(ofValue: format))
        try check(AudioObjectGetPropertyData(tap, &formatAddress, 0, nil, &size, &format), "read tap format")
        guard format.mFormatID == kAudioFormatLinearPCM, format.mChannelsPerFrame == 1,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32,
              format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0 else {
            throw MacAudioError("This output device doesn’t support a mono Float32 system tap.")
        }
        let encoder = try MacAudioEncoder(rate: format.mSampleRate, output: output, fail: fail)

        // Tap only. Never add the default device's hardware inputs, set a system
        // default, or write a volume or mute property.
        let properties: [String: Any] = [
            kAudioAggregateDeviceNameKey: description.name,
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString]]
        ]
        try check(AudioHardwareCreateAggregateDevice(properties as CFDictionary, &device), "create tap device")
        try installIO(encoder)
        try Task.checkCancellation()
        try check(AudioDeviceStart(device, proc), "start system audio", .permission)
        try Task.checkCancellation()
    }

    // Construct HAL blocks outside MainActor isolation.
    private func installIO(_ encoder: MacAudioEncoder) throws {
        let changed: AudioObjectPropertyListenerBlock = { _, _ in encoder.invalidate() }
        try check(AudioObjectAddPropertyListenerBlock(tap, &formatAddress, .main, changed), "monitor tap")
        listener = changed
        try check(AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil) { _, input, _, _, _ in
            encoder.receive(input)
        }, "attach system audio reader")
    }

    private func check(_ status: OSStatus, _ action: String, _ cause: MacAudioStop = .capture) throws {
        guard status == noErr else {
            throw MacAudioError("Couldn’t \(action) (\(status)). Check System Audio Recording access in Privacy & Security.", cause)
        }
    }

    func stop() {
        if let proc {
            AudioDeviceStop(device, proc)
            AudioDeviceDestroyIOProcID(device, proc)
            self.proc = nil
        }
        if let listener {
            AudioObjectRemovePropertyListenerBlock(tap, &formatAddress, .main, listener)
            self.listener = nil
        }
        if device != 0 { AudioHardwareDestroyAggregateDevice(device); device = 0 }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap); tap = 0 }
    }

    deinit { stop() }
}

/// macOS 14.0–14.1 has no process taps. Register only an audio output.
private final class ScreenAudio: NSObject, MacAudioCapture, SCStreamOutput, SCStreamDelegate {
    private let encoder: MacAudioEncoder
    private let fail: @MainActor (Error) -> Void
    private var stream: SCStream?

    @MainActor
    init(display: SCDisplay, output: @escaping @MainActor (Data) -> Void,
         fail: @escaping @MainActor (Error) -> Void) throws {
        encoder = try MacAudioEncoder(rate: 48_000, output: output, fail: fail)
        self.fail = fail
        super.init()
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.channelCount = 1
        config.sampleRate = 48_000
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(seconds: 1, preferredTimescale: 1)
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: DispatchQueue(label: "host.audio"))
        self.stream = stream
    }

    @MainActor
    func start() async throws {
        guard let stream else { throw CancellationError() }
        try await stream.startCapture()
        if self.stream == nil {
            try? await stream.stopCapture()
            throw CancellationError()
        }
    }

    func stop() {
        stream?.stopCapture(completionHandler: nil)
        stream = nil
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor [fail] in fail(error) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        if type == .audio { encoder.receiveScreenAudio(buffer) }
    }
}

extension MacAudioEncoder {
    func receiveScreenAudio(_ buffer: CMSampleBuffer) {
        guard buffer.isValid, buffer.dataReadiness == .ready, buffer.numSamples > 0 else { return }
        guard let format = buffer.formatDescription?.audioStreamBasicDescription,
              format.mSampleRate == 48_000, format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32,
              format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0, format.mChannelsPerFrame == 1 else {
            invalidate()
            return
        }
        do {
            try buffer.withAudioBufferList { list, _ in receive(list.unsafePointer) }
        } catch {
            invalidate()
        }
    }
}
