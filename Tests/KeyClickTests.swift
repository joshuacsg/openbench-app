// Offline macOS check. Decodes files only, with no audio engine or playback.
// d=$(mktemp -d) && TMPDIR="$d" swiftc -module-cache-path "$d/modules" iOS/KeyClicks.swift Tests/KeyClickTests.swift -o "$d/check" && TMPDIR="$d" "$d/check"
import AVFoundation
import Foundation

@main
private enum KeyClickTests {
    static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let letters = Set("abcdefghijklmnopqrstuvwxyz".map(KeyClick.character))
        precondition(letters == [.low, .mid, .high, .bright])
        var files = Set<Data>()
        for click in KeyClick.allCases {
            let data = click.wav()
            precondition(data == click.wav(), "Unstable synthesis for \(click)")
            precondition(files.insert(data).inserted, "Duplicate sound for \(click)")
            let url = directory.appendingPathComponent("\(click.rawValue).wav")
            try data.write(to: url)
            let file = try AVAudioFile(forReading: url)
            let format = file.fileFormat
            precondition(format.channelCount == 1 && format.sampleRate == 24_000)
            precondition(format.commonFormat == .pcmFormatInt16)
            precondition((600...1200).contains(file.length)) // 25–50 ms
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                          frameCapacity: AVAudioFrameCount(file.length))!
            try file.read(into: buffer)
            precondition(buffer.frameLength == file.length)
            let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0],
                                              count: Int(buffer.frameLength)).map(Double.init)
            checkLevels(samples, click)
        }
        precondition(files.reduce(0) { $0 + $1.count } <= 20 * 1024)
        print("Key click checks passed (\(files.count) unique PCM sounds)")
    }

    private static func checkLevels(_ samples: [Double], _ click: KeyClick) {
        func rms(_ slice: ArraySlice<Double>) -> Double {
            sqrt(slice.reduce(0) { $0 + $1 * $1 } / Double(slice.count))
        }
        let peak = samples.map(abs).max()!
        let mean = samples.reduce(0, +) / Double(samples.count)
        precondition(samples.first == 0 && samples.last == 0)
        precondition((0.35...0.5).contains(peak), "Peak out of range for \(click)")
        precondition((0.05...0.09).contains(rms(samples[...])), "RMS out of range for \(click)")
        precondition(abs(mean) < 0.0001, "DC offset for \(click)")
        precondition(rms(samples.prefix(144)) > 0.1, "Weak first 6 ms for \(click)")
        precondition(rms(samples.suffix(120)) < 0.003, "Abrupt tail for \(click)")
    }
}
