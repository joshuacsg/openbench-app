import CoreAudio
import Foundation
import os

/// Own one instance per host. Call stop on disable, disconnect and application termination.
@MainActor
final class MicrophoneOutput {
    private let hal: any MicrophoneHAL
    private var session: MicrophoneSession?
    /// `start` is still opening its session. Core Audio may call back meanwhile.
    private var starting = false
    private var monitor: Task<Void, Never>?
    /// The input a session replaced, kept until it is selected again.
    private var replacedInput: String?

    /// Optional UI hook. A failed writer never restarts itself.
    var onDeviceLost: (() -> Void)?

    init() { hal = SystemMicrophoneHAL() }
    init(hal: any MicrophoneHAL) { self.hal = hal }

    var isInstalled: Bool { hal.microphone() != nil }

    /// Reads the current selection. Nil when no session replaced the input.
    var previousInputRestored: Bool? {
        replacedInput.map { uid in
            guard session == nil, let current = hal.defaultInput() else { return false }
            return current == hal.resolve(uid)
        }
    }

    /// True as well when an earlier run left it selected.
    var isDefaultInput: Bool { hal.microphone().map { $0 == hal.defaultInput() } ?? false }

    func start(useAsDefault: Bool) throws {
        if stop() { replacedInput = nil }
        guard let device = hal.microphone() else { throw MicrophoneError.unavailable }
        starting = true
        defer { starting = false }
        let next = try MicrophoneSession(hal: hal, device: device, useAsDefault: useAsDefault)
        session = next
        replacedInput = next.previousUID ?? replacedInput
        monitor = Task { [weak self, weak next] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(750)) }
                catch { return }
                guard let self, let next, self.session === next else { return }
                guard self.hal.microphone() == next.device, next.send(.keepAlive) == noErr else {
                    self.lost(next)
                    return
                }
            }
        }
    }

    /// Opens and closes one session without audio or a change of input. nil when
    /// the driver is missing or this instance is sharing. It knows only its own
    /// session, so call it on the instance that also carries the viewer's audio.
    func probe() -> OSStatus? {
        guard session == nil, !starting, let device = hal.microphone() else { return nil }
        do {
            try MicrophoneSession(hal: hal, device: device, useAsDefault: false).close()
            return noErr
        } catch MicrophoneError.rejected(let status) {
            return status
        } catch { return kAudioHardwareUnspecifiedError }
    }

    /// Raw signed Int16 little-endian mono at 24 kHz, at most 100 ms per call.
    func push(_ pcm: Data) {
        guard let session, !pcm.isEmpty, pcm.count <= 4800, pcm.count.isMultiple(of: 2) else { return }
        session.enqueue(pcm) { [weak self, weak session] in
            guard let session else { return }
            self?.lost(session)
        }
    }

    /// Returns whether the previous input is selected again. Core Audio can take
    /// a moment, so ask `previousInputRestored` later before calling it lost.
    @discardableResult
    func stop() -> Bool {
        monitor?.cancel()
        monitor = nil
        session?.close()
        session = nil
        return previousInputRestored ?? true
    }

    private func lost(_ failed: MicrophoneSession) {
        guard session === failed else { return }
        stop()
        onDeviceLost?()
    }

    deinit {
        monitor?.cancel()
        session?.close()
    }
}

private enum MicrophoneError: LocalizedError {
    case unavailable, previousInput, inputChanged, rejected(OSStatus), defaultInput(OSStatus)

    var errorDescription: String? {
        switch self {
        case .unavailable: return "FastPort Microphone is missing or unavailable."
        case .previousInput: return "Could not identify the current input for later restoration."
        case .inputChanged: return "The default input changed while starting FastPort Microphone."
        case .rejected(let status): return "FastPort Microphone rejected the session (\(status)). Check host signing and other active sessions."
        case .defaultInput(let status): return "Could not select FastPort Microphone as the default input (\(status))."
        }
    }
}

private final class MicrophoneSession: Sendable {
    enum Command: UInt8 { case open = 1, audio, close, keepAlive }

    let device: AudioObjectID
    private let hal: any MicrophoneHAL
    let previousUID: String?
    private let token = withUnsafeBytes(of: UUID().uuid) { Data($0) }
    private let writer = DispatchQueue(label: "com.joshiee.fastport.microphone.writer", qos: .userInitiated)
    private let slots = DispatchSemaphore(value: 3)
    private let closed = OSAllocatedUnfairLock(initialState: false)

    init(hal: any MicrophoneHAL, device: AudioObjectID, useAsDefault: Bool) throws {
        self.hal = hal
        self.device = device
        var previousDevice: AudioObjectID?
        if useAsDefault {
            guard let old = hal.defaultInput(), let uid = hal.uid(of: old) else {
                throw MicrophoneError.previousInput
            }
            previousDevice = old
            previousUID = old == device ? nil : uid
        } else {
            previousUID = nil
        }
        let status = send(.open)
        guard status == noErr else { throw MicrophoneError.rejected(status) }
        if previousUID != nil {
            // Authentication can take time. Preserve a selection made during open.
            guard hal.defaultInput() == previousDevice else {
                _ = send(.close)
                throw MicrophoneError.inputChanged
            }
            let result = hal.select(device)
            guard result == noErr else {
                close()
                throw MicrophoneError.defaultInput(result)
            }
        }
    }

    func send(_ command: Command, _ pcm: Data = Data()) -> OSStatus {
        var packet = Data([command.rawValue])
        packet.append(token)
        packet.append(pcm)
        return hal.write(packet, to: device)
    }

    // Bound outstanding IPC and discard stale work if the audio service stalls.
    func enqueue(_ pcm: Data, failure: @escaping @MainActor @Sendable () -> Void) {
        guard slots.wait(timeout: .now()) == .success else { return }
        let queued = ContinuousClock.now
        writer.async { [weak self] in
            guard let self else { return }
            defer { self.slots.signal() }
            guard !self.closed.withLock({ $0 }),
                  queued.duration(to: .now) < .milliseconds(100) else { return }
            if self.send(.audio, pcm) != noErr {
                Task { @MainActor in failure() }
            }
        }
    }

    func close() {
        // Cancel queued work, then revoke the token. A write already in flight
        // either precedes the driver's flush or fails its session check.
        closed.withLock { $0 = true }
        _ = send(.close)
        guard let previousUID, hal.uid(of: device) == SystemMicrophoneHAL.deviceUID,
              let old = hal.resolve(previousUID), hal.alive(old),
              hal.defaultInput() == device else { return }
        _ = hal.select(old)
    }
}

// Narrow seam for offline lifecycle tests. No device is opened for capture.
protocol MicrophoneHAL: Sendable {
    func microphone() -> AudioObjectID?
    func resolve(_ uid: String) -> AudioObjectID?
    func uid(of device: AudioObjectID) -> String?
    func alive(_ device: AudioObjectID) -> Bool
    func defaultInput() -> AudioObjectID?
    func select(_ device: AudioObjectID) -> OSStatus
    func write(_ packet: Data, to device: AudioObjectID) -> OSStatus
}

private struct SystemMicrophoneHAL: MicrophoneHAL {
    static let deviceUID = "com.joshiee.fastport.microphone.input"
    private let system = AudioObjectID(kAudioObjectSystemObject)
    private let feed: AudioObjectPropertySelector = 0x66704D31 // 'fpM1'

    private func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private func number(_ object: AudioObjectID, _ key: AudioObjectPropertySelector,
                        qualifier: String? = nil) -> UInt32? {
        var property = address(key)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout.size(ofValue: value))
        let status: OSStatus
        if let qualifier {
            var string = qualifier as CFString
            status = withUnsafePointer(to: &string) {
                AudioObjectGetPropertyData(object, &property, UInt32(MemoryLayout<CFString>.size),
                                           $0, &size, &value)
            }
        } else {
            status = AudioObjectGetPropertyData(object, &property, 0, nil, &size, &value)
        }
        return status == noErr && size == MemoryLayout<UInt32>.size && value != 0 ? value : nil
    }

    func microphone() -> AudioObjectID? {
        var property = address(feed)
        var writable = DarwinBoolean(false)
        guard let device = resolve(Self.deviceUID), alive(device),
              let plugin = number(system, kAudioHardwarePropertyTranslateBundleIDToPlugIn,
                                  qualifier: "com.joshiee.fastport.microphone"),
              number(device, kAudioObjectPropertyOwner) == plugin,
              AudioObjectIsPropertySettable(device, &property, &writable) == noErr,
              writable.boolValue else { return nil }
        return device
    }

    func resolve(_ uid: String) -> AudioObjectID? {
        number(system, kAudioHardwarePropertyTranslateUIDToDevice, qualifier: uid)
    }

    func uid(of device: AudioObjectID) -> String? {
        var property = address(kAudioDevicePropertyDeviceUID)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioObjectGetPropertyData(device, &property, 0, nil, &size, &value) == noErr,
              let value else { return nil }
        return value.takeRetainedValue() as String
    }

    func alive(_ device: AudioObjectID) -> Bool {
        number(device, kAudioDevicePropertyDeviceIsAlive) != nil
    }

    func defaultInput() -> AudioObjectID? {
        number(system, kAudioHardwarePropertyDefaultInputDevice)
    }

    func select(_ device: AudioObjectID) -> OSStatus {
        var property = address(kAudioHardwarePropertyDefaultInputDevice)
        var value = device
        return AudioObjectSetPropertyData(system, &property, 0, nil, UInt32(MemoryLayout.size(ofValue: value)), &value)
    }

    func write(_ packet: Data, to device: AudioObjectID) -> OSStatus {
        var property = address(feed)
        var data = packet as CFData
        return withUnsafePointer(to: &data) {
            AudioObjectSetPropertyData(device, &property, 0, nil, UInt32(MemoryLayout<CFData>.size), $0)
        }
    }
}
