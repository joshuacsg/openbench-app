import AVFAudio
import Foundation

/// Mono 48 kHz 16-bit audio in a CAF file. The length field stays "unknown"
/// until the take ends, which CAF allows, so a take cut off by a crash is
/// already a valid file and never needs repair.
final class NarrationWriter {
    static let sampleRate = 48_000
    fileprivate static let header = 68

    let url: URL
    private(set) var samples = 0
    private let file: FileHandle
    private var unsynced = 0

    /// Takes stay on this device, so a backup must not carry them away.
    static func makeFolder(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var folder = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
    }

    init(url: URL) throws {
        self.url = url
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: "caff".utf8)
        append(UInt16(1))
        append(UInt16(0))
        data.append(contentsOf: "desc".utf8)
        append(Int64(32))
        append(Double(Self.sampleRate).bitPattern)
        data.append(contentsOf: "lpcm".utf8)
        for value in [UInt32(2), 2, 1, 1, 16] { append(value) } // little endian, 2 bytes, 1 frame, mono, 16 bits
        data.append(contentsOf: "data".utf8)
        append(Int64(-1))
        append(UInt32(0))
        guard !FileManager.default.fileExists(atPath: url.path(percentEncoded: false)),
              FileManager.default.createFile(atPath: url.path(percentEncoded: false), contents: data,
                                             attributes: [.protectionKey: FileProtectionType.completeUnlessOpen]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        file = try FileHandle(forWritingTo: url)
        try file.seekToEnd()
    }

    /// Bytes reach the system at once. They are forced to storage every second.
    func append(_ pcm: [Int16]) throws {
        guard !pcm.isEmpty else { return }
        do {
            try file.write(contentsOf: pcm.withUnsafeBytes { Data($0) })
        } catch {
            // Drop a partial write, so the count matches the file.
            try? file.truncate(atOffset: UInt64(Self.header + samples * 2))
            throw error
        }
        samples += pcm.count
        unsynced += pcm.count
        if unsynced >= Self.sampleRate {
            unsynced = 0
            try file.synchronize()
        }
    }

    func finish() throws {
        defer { try? file.close() }
        try file.seek(toOffset: 56)
        try file.write(contentsOf: withUnsafeBytes(of: Int64(samples * 2 + 4).bigEndian) { Data($0) })
        try file.synchronize()
    }
}

/// One recording on this device. Reading it never changes the file.
struct NarrationTake: Identifiable, Equatable, Sendable {
    let url: URL
    let samples: Int
    let date: Date
    /// The app ended before the take did.
    let recovered: Bool

    var id: URL { url }
    var duration: TimeInterval { Double(samples) / Double(NarrationWriter.sampleRate) }
    var bytes: Int { NarrationWriter.header + samples * 2 }

    init?(url: URL) {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let head = try? file.read(upToCount: NarrationWriter.header), head.count == NarrationWriter.header,
              head.prefix(4) == Data("caff".utf8), head[52..<56] == Data("data".utf8),
              let end = try? file.seekToEnd() else { return nil }
        let present = (Int(end) - NarrationWriter.header) / 2
        let length = head[56..<64].reduce(Int64(0)) { $0 << 8 | Int64($1) }
        recovered = length < 4
        samples = recovered ? present : min(present, Int(length - 4) / 2)
        guard samples > 0 else { return nil }
        self.url = url
        let values = try? url.resourceValues(forKeys: [.creationDateKey])
        date = values?.creationDate ?? .distantPast
    }

    /// The same samples in a format every editor opens. The take is only read.
    func exportWAV(to destination: URL) throws {
        let bytes = samples * 2
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: "RIFF".utf8)
        append(UInt32(36 + bytes))
        data.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1)) // PCM
        append(UInt16(1)) // channels
        append(UInt32(NarrationWriter.sampleRate))
        append(UInt32(NarrationWriter.sampleRate * 2))
        append(UInt16(2)) // block alignment
        append(UInt16(16))
        data.append(contentsOf: "data".utf8)
        append(UInt32(bytes))
        try data.write(to: destination)
        let source = try FileHandle(forReadingFrom: url), output = try FileHandle(forWritingTo: destination)
        defer { try? source.close(); try? output.close() }
        try source.seek(toOffset: UInt64(NarrationWriter.header))
        try output.seekToEnd()
        var left = bytes
        while left > 0 {
            guard let part = try source.read(upToCount: min(left, 1 << 20)), !part.isEmpty else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try output.write(contentsOf: part)
            left -= part.count
        }
    }
}

/// Carries microphone buffers to the file. The audio callback copies and
/// queues, a serial queue converts and writes. Falling behind is a failure
/// the person sees, never a silent gap.
final class NarrationPipeline: @unchecked Sendable {
    enum Failure: Error, Equatable { case overflow(lost: Int), space, limit, format, write }

    struct Progress: Equatable, Sendable {
        var received = 0
        var written = 0
        /// Loudest sample since the last reading, 0 to 1.
        var peak: Float = 0
        var failure: Failure?
    }

    static let maximumSamples = 60 * 60 * NarrationWriter.sampleRate
    static let reserve: Int64 = 50_000_000

    private let writer: NarrationWriter
    private let converter: AVAudioConverter?
    private let input: AVAudioFormat
    private let capacity: Int
    private let freeSpace: @Sendable () -> Int64
    private let onFailure: @Sendable (Failure) -> Void
    private let queue = DispatchQueue(label: "fastport.narration", qos: .userInitiated)
    private let lock = NSLock()
    private var progress = Progress()
    private var waiting = 0
    private var open = true
    private var untilCheck = 0

    init(writer: NarrationWriter, format: AVAudioFormat, seconds: Double = 10,
         freeSpace: @escaping @Sendable () -> Int64, onFailure: @escaping @Sendable (Failure) -> Void) throws {
        guard format.commonFormat == .pcmFormatFloat32, format.sampleRate >= 8_000, format.channelCount > 0,
              let mono = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 1),
              let output = AVAudioFormat(standardFormatWithSampleRate: Double(NarrationWriter.sampleRate), channels: 1) else {
            throw Failure.format
        }
        self.writer = writer
        self.freeSpace = freeSpace
        self.onFailure = onFailure
        input = mono
        capacity = Int(seconds * format.sampleRate)
        if mono.sampleRate == output.sampleRate {
            converter = nil
        } else {
            guard let converter = AVAudioConverter(from: mono, to: output) else { throw Failure.format }
            self.converter = converter
        }
    }

    func read() -> Progress {
        lock.withLock {
            defer { progress.peak = 0 }
            return progress
        }
    }

    /// Called on the audio thread that delivers taps.
    func receive(_ buffer: AVAudioPCMBuffer) {
        let count = Int(buffer.frameLength), channels = Int(buffer.format.channelCount)
        guard count > 0, let data = buffer.floatChannelData else { return }
        var mono = [Float](repeating: 0, count: count)
        let interleaved = buffer.format.isInterleaved
        for channel in 0..<channels {
            for frame in 0..<count {
                mono[frame] += interleaved ? data[0][frame * channels + channel] : data[channel][frame]
            }
        }
        var peak: Float = 0
        for frame in 0..<count {
            mono[frame] /= Float(channels)
            peak = max(peak, abs(mono[frame]))
        }
        let accepted: Bool? = lock.withLock {
            guard open else { return nil }
            guard waiting + count <= capacity else { return false }
            waiting += count
            progress.received += count
            progress.peak = max(progress.peak, peak)
            return true
        }
        switch accepted {
        case true?: queue.async { [self, mono] in write(mono) }
        case false?: fail(.overflow(lost: count))
        case nil: break
        }
    }

    /// Writes everything queued so far, then closes the file. Safe to call
    /// after a failure. Returns the number of samples in the take.
    func finish() throws -> Int {
        lock.withLock { open = false }
        return try queue.sync {
            if lock.withLock({ progress.failure }) == nil, converter != nil { convert(nil) }
            try writer.finish()
            return writer.samples
        }
    }

    private func fail(_ failure: Failure) {
        let first = lock.withLock {
            open = false
            guard progress.failure == nil else { return false }
            progress.failure = failure
            return true
        }
        if first { onFailure(failure) }
    }

    private func write(_ mono: [Float]) {
        defer { lock.withLock { waiting -= mono.count } }
        // Buffers queued before an overflow are still good. After a failed
        // write nothing later may follow, or the take would have a hole.
        switch lock.withLock({ progress.failure }) {
        case nil, .overflow?: break
        default: return
        }
        if converter == nil { store(mono) } else { convert(mono) }
    }

    private func convert(_ mono: [Float]?) {
        guard let converter else { return }
        var source: AVAudioPCMBuffer?
        if let mono {
            source = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(mono.count))
            source?.frameLength = AVAudioFrameCount(mono.count)
            mono.withUnsafeBufferPointer { source?.floatChannelData?[0].update(from: $0.baseAddress!, count: $0.count) }
        }
        nonisolated(unsafe) var pending = source
        let ended = mono == nil
        while true {
            guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: 8_192) else { return fail(.format) }
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, status in
                guard let buffer = pending else {
                    status.pointee = ended ? .endOfStream : .noDataNow
                    return nil
                }
                pending = nil
                status.pointee = .haveData
                return buffer
            }
            guard error == nil, status != .error else { return fail(.format) }
            if output.frameLength > 0 {
                store(Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength))))
            }
            if status != .haveData { return }
        }
    }

    private func store(_ mono: [Float]) {
        let room = Self.maximumSamples - writer.samples
        let pcm = mono.prefix(room).map { Int16((min(1, max(-1, $0)) * 32_767).rounded()) }
        do { try writer.append(pcm) } catch { return fail(.write) }
        lock.withLock { progress.written = writer.samples }
        if mono.count >= room { return fail(.limit) }
        untilCheck -= pcm.count
        if untilCheck <= 0 {
            untilCheck = NarrationWriter.sampleRate
            if freeSpace() < Self.reserve { fail(.space) }
        }
    }
}
