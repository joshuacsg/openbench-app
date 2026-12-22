import AVFAudio
import Foundation

/// A five-minute take with one click per second, delivered the way hardware
/// does it: in uneven buffers, off the main thread.
@main
@MainActor
private enum NarrationWriterTests {
    private nonisolated static let rate = 48_000

    private nonisolated static func click(_ index: Int) -> Float {
        index % rate == 0 ? 0.9 : index % rate == 1 ? -0.9 : 0.001 * Float(index % 7)
    }

    private nonisolated static func buffer(from start: Int, count: Int, format: AVAudioFormat) -> AVAudioPCMBuffer {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
        buffer.frameLength = AVAudioFrameCount(count)
        for channel in 0..<Int(format.channelCount) {
            for frame in 0..<count { buffer.floatChannelData![channel][frame] = click(start + frame) }
        }
        return buffer
    }

    /// Deliver `total` frames without letting the bounded queue overflow.
    /// `at` runs before the buffer that contains each listed frame.
    private nonisolated static func feed(_ pipeline: NarrationPipeline, total: Int, format: AVAudioFormat,
                                         at marks: [Int] = [], _ action: (Int) -> Void = { _ in }) {
        let sizes = [4_800, 1_024, 4_410, 512, 9_600, 37, 4_799]
        var sent = 0, turn = 0, next = 0
        while sent < total {
            let count = min(total - sent, sizes[turn % sizes.count])
            if next < marks.count, sent + count > marks[next] { action(next); next += 1 }
            pipeline.receive(buffer(from: sent, count: count, format: format))
            sent += count
            turn += 1
            while pipeline.read().received - pipeline.read().written > 5 * rate, pipeline.read().failure == nil { usleep(200) }
        }
    }

    private static func pcm(_ url: URL, header: Int) throws -> [Int16] {
        let data = try Data(contentsOf: url).dropFirst(header)
        return data.withUnsafeBytes { bytes in (0..<bytes.count / 2).map { bytes.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self) } }
    }

    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "narration-\(UUID().uuidString)", directoryHint: .isDirectory)
        let arguments = CommandLine.arguments
        if arguments.count == 3, arguments[1] == "record-until-killed" { try child(URL(filePath: arguments[2])) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let mono = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1)!

        try fiveMinutes(root, format: mono)
        try resampled(root)
        try limits(root, format: mono)
        try killed(root)
        ownership()
        print("Narration checks passed")
    }

    private static func fiveMinutes(_ root: URL, format: AVAudioFormat) throws {
        // The live connection shares only the audio desk with a recording. Drop
        // and restore it three times, exactly as ViewerCompanion does.
        let desk = AudioDesk(), viewer = NSObject(), recorder = NSObject()
        var listeningStopped = 0, recordingStopped = 0, refused = 0
        precondition(desk.claim(.listening, by: viewer) { listeningStopped += 1 })
        precondition(desk.claim(.narration, by: recorder) { recordingStopped += 1 })
        precondition(listeningStopped == 1 && desk.active == [.narration])

        let url = root.appending(path: "five.caf")
        let pipeline = try NarrationPipeline(writer: NarrationWriter(url: url), format: format,
                                             freeSpace: { .max }, onFailure: { preconditionFailure("\($0)") })
        let total = 5 * 60 * rate
        feed(pipeline, total: total, format: format, at: [61, 150, 239].map { $0 * rate }) { _ in
            desk.release(.listening, by: viewer) // connection lost
            desk.release(.microphone, by: viewer)
            if !desk.claim(.listening, by: viewer, stop: {}) { refused += 1 } // and back
            if !desk.claim(.microphone, by: viewer, stop: {}) { refused += 1 }
        }
        let received = pipeline.read().received
        let written = try pipeline.finish()
        precondition(received == 14_400_000 && written == 14_400_000, "\(received) in, \(written) out")
        precondition(refused == 6 && recordingStopped == 0 && desk.active == [.narration])

        let take = NarrationTake(url: url)!
        precondition(take.samples == 14_400_000 && !take.recovered && take.duration == 300)
        let samples = try pcm(url, header: 68)
        precondition(samples.count == 14_400_000)
        var misplaced = 0
        for index in samples.indices where samples[index] != Int16((click(index) * 32_767).rounded()) { misplaced += 1 }
        precondition(misplaced == 0, "\(misplaced) samples differ")
        precondition(samples.indices.filter { samples[$0] > 20_000 } == (0..<300).map { $0 * rate })

        // The system's own reader agrees, and exporting leaves the take alone.
        let audio = try AVAudioFile(forReading: url)
        precondition(audio.length == 14_400_000 && audio.fileFormat.sampleRate == 48_000 && audio.fileFormat.channelCount == 1)
        let original = try Data(contentsOf: url)
        let changed = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        let wav = root.appending(path: "five.wav")
        try take.exportWAV(to: wav)
        precondition(try! pcm(wav, header: 44) == samples)
        let exported = try AVAudioFile(forReading: wav)
        precondition(exported.length == 14_400_000 && exported.fileFormat.sampleRate == 48_000)
        let after = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        precondition(try! Data(contentsOf: url) == original && after == changed)
        print("Five minutes, three dropped connections: 14400000 samples in, 14400000 out, 300 clicks in place, WAV identical, take unchanged")
    }

    private static func resampled(_ root: URL) throws {
        // Bluetooth and some interfaces run at other rates, some in stereo.
        for (input, channels) in [(44_100, 1), (16_000, 1), (96_000, 2)] {
            let format = AVAudioFormat(standardFormatWithSampleRate: Double(input), channels: AVAudioChannelCount(channels))!
            let url = root.appending(path: "\(input).caf")
            let pipeline = try NarrationPipeline(writer: NarrationWriter(url: url), format: format,
                                                 freeSpace: { .max }, onFailure: { preconditionFailure("\($0)") })
            var sent = 0
            while sent < input * 20 {
                pipeline.receive(buffer(from: sent, count: input / 10, format: format))
                sent += input / 10
                while pipeline.read().received * 48 / (input / 1000) - pipeline.read().written > 5 * rate { usleep(200) }
            }
            let written = try pipeline.finish()
            precondition(abs(written - 20 * rate) <= 48, "\(input) Hz gave \(written) samples for 20 s")
            print("20 s at \(input) Hz, \(channels) channel(s): \(written) samples at 48 kHz")
        }
    }

    private final class Failures: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [NarrationPipeline.Failure] = []
        func add(_ failure: NarrationPipeline.Failure) { lock.withLock { list.append(failure) } }
        var all: [NarrationPipeline.Failure] { lock.withLock { list } }
    }

    private static func limits(_ root: URL, format: AVAudioFormat) throws {
        // Falling behind: everything accepted is written, the loss is reported once.
        var failures = Failures()
        var url = root.appending(path: "overflow.caf")
        var pipeline = try NarrationPipeline(writer: NarrationWriter(url: url), format: format, seconds: 0.05,
                                             freeSpace: { usleep(50_000); return .max }, onFailure: { [failures] in failures.add($0) })
        for index in 0..<40 { pipeline.receive(buffer(from: index * 1_024, count: 1_024, format: format)) }
        var written = try pipeline.finish()
        precondition(failures.all == [.overflow(lost: 1_024)] && written == pipeline.read().received && written < 40 * 1_024)
        precondition(NarrationTake(url: url)?.samples == written)

        // Running out of space stops at the last whole second that was checked.
        failures = Failures()
        url = root.appending(path: "space.caf")
        pipeline = try NarrationPipeline(writer: NarrationWriter(url: url), format: format,
                                         freeSpace: { 49_999_999 }, onFailure: { [failures] in failures.add($0) })
        pipeline.receive(buffer(from: 0, count: rate, format: format))
        written = try pipeline.finish()
        precondition(failures.all == [.space] && written == rate && NarrationTake(url: url)?.samples == rate)

        // An empty take is not listed, and a file is never overwritten.
        url = root.appending(path: "empty.caf")
        pipeline = try NarrationPipeline(writer: NarrationWriter(url: url), format: format, freeSpace: { .max }, onFailure: { _ in })
        written = try pipeline.finish()
        precondition(written == 0 && NarrationTake(url: url) == nil)
        do { _ = try NarrationWriter(url: url); preconditionFailure("Overwrote a take") } catch {}
        print("Overflow, low space, empty take and existing file passed")
    }

    private nonisolated static func child(_ url: URL) throws -> Never {
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1)!
        let pipeline = try NarrationPipeline(writer: NarrationWriter(url: url), format: format, freeSpace: { .max }, onFailure: { _ in })
        var sent = 0
        while true {
            pipeline.receive(buffer(from: sent, count: 4_800, format: format))
            sent += 4_800
            FileHandle.standardOutput.write(Data("\(sent)\n".utf8))
            usleep(100_000)
        }
    }

    private static func killed(_ root: URL) throws {
        for round in 0..<3 {
            let url = root.appending(path: "killed\(round).caf")
            let process = Process(), pipe = Pipe()
            process.executableURL = Bundle.main.executableURL
            process.arguments = ["record-until-killed", url.path]
            process.standardOutput = pipe
            try process.run()
            usleep(2_300_000 + UInt32(round) * 37_000)
            kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
            let sent = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .split(separator: "\n").compactMap { Int($0) }.max() ?? 0
            guard let take = NarrationTake(url: url) else { preconditionFailure("Nothing recovered") }
            precondition(take.recovered && sent > rate && sent - take.samples <= rate, "\(sent) sent, \(take.samples) recovered")
            let samples = try pcm(url, header: 68)
            precondition(samples.prefix(take.samples).indices.allSatisfy { samples[$0] == Int16((click($0) * 32_767).rounded()) })
            let audio = try AVAudioFile(forReading: url)
            precondition(audio.length == take.samples, "The system reads \(audio.length)")
            let wav = root.appending(path: "killed\(round).wav")
            try take.exportWAV(to: wav)
            precondition(try! pcm(wav, header: 44) == Array(samples.prefix(take.samples)))
            print("Killed after \(sent) samples: recovered \(take.samples), lost \(max(0, sent - take.samples))")
        }
    }

    private static func ownership() {
        // Every ordered pair of different uses, spelled out.
        let expected: [AudioDesk.Use: [AudioDesk.Use: AudioDesk.Rule]] = [
            .listening: [.microphone: .allow, .dictation: .refuse, .narration: .refuse, .review: .replace],
            .microphone: [.listening: .allow, .dictation: .refuse, .narration: .refuse, .review: .replace],
            .dictation: [.listening: .replace, .microphone: .replace, .narration: .refuse, .review: .replace],
            .narration: [.listening: .replace, .microphone: .refuse, .dictation: .refuse, .review: .replace],
            .review: [.listening: .replace, .microphone: .refuse, .dictation: .refuse, .narration: .refuse]
        ]
        var pairs = 0
        for next in AudioDesk.Use.allCases {
            for current in AudioDesk.Use.allCases where current != next {
                pairs += 1
                let rule = expected[next]![current]!
                precondition(AudioDesk.rule(starting: next, while: current) == rule, "\(next) while \(current)")
                let desk = AudioDesk(), first = NSObject(), second = NSObject()
                var stopped = 0
                precondition(desk.claim(current, by: first) { stopped += 1 })
                let started = desk.claim(next, by: second, stop: {})
                precondition(started == (rule != .refuse) && stopped == (rule == .replace ? 1 : 0))
                precondition(desk.active == (rule == .refuse ? [current] : rule == .replace ? [next] : [current, next]))
            }
        }
        // Any order of starts and stops by three owners.
        var random = SystemRandomNumberGenerator()
        let desk = AudioDesk(), owners = [NSObject(), NSObject(), NSObject()]
        for _ in 0..<20_000 {
            let use = AudioDesk.Use.allCases.randomElement(using: &random)!, owner = owners.randomElement(using: &random)!
            if Bool.random(using: &random) { _ = desk.claim(use, by: owner, stop: {}) } else { desk.release(use, by: owner) }
            precondition(!desk.active.isSuperset(of: [.narration, .microphone]) && !desk.active.isSuperset(of: [.narration, .listening]))
        }
        print("\(pairs) ordered pairs follow the table, 20000 random changes never put a recording beside the live microphone")
    }
}
