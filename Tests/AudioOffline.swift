// Run with Scripts/test-audio.sh. No audio session, device, tap, or screen access.
import AVFAudio
import CoreMedia
import CoreAudio
import Foundation

@main
@MainActor
struct AudioOffline {
    static func main() async throws {
        testPlayback()
        if #available(macOS 14.2, *) {
            for quiet in [false, true] {
                let tap = MacAudioSource.tapDescription(quiet: quiet)
                precondition(tap.isPrivate && tap.isMono && tap.isMixdown && tap.isExclusive)
                precondition(tap.muteBehavior == (quiet ? .mutedWhenTapped : .unmuted))
            }
        }
        for rate in [8_000, 16_000, 24_000, 44_100, 48_000, 96_000] {
            try testConversion(rate)
        }
        try testOverflow()
        try testScreenBuffer()
        try await testCancellation()
        try await testDelivery()
        print("Audio offline checks passed")
    }

    private static func testCancellation() async throws {
        let source = MacAudioSource()
        // Cancel before entry. start checks cancellation before touching HAL.
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            precondition(Task.isCancelled)
            try await source.start(quiet: false) { _ in fatalError("Output after cancellation") }
        }
        do {
            try await task.value
            fatalError("Cancelled startup succeeded")
        } catch is CancellationError {}
        source.stop()
        source.stop()
    }

    private static func testScreenBuffer() throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960)!
        input.frameLength = 960
        input.floatChannelData![0].update(repeating: 0.25, count: 960)
        var sample: CMSampleBuffer?
        let status = CMAudioSampleBufferCreateWithPacketDescriptions(
            allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil,
            refcon: nil, formatDescription: format.formatDescription, sampleCount: 960,
            presentationTimeStamp: .zero, packetDescriptions: nil, sampleBufferOut: &sample
        )
        precondition(status == noErr)
        let buffer = sample!
        precondition(CMSampleBufferSetDataBufferFromAudioBufferList(
            buffer, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: 0, bufferList: input.audioBufferList
        ) == noErr)
        precondition(CMSampleBufferSetDataReady(buffer) == noErr)
        let (mac, _) = try makePair(48_000)
        mac.receiveScreenAudio(buffer)
        let packet = try mac.drain()!
        precondition((900...960).contains(packet.count))
        let player = ViewerPlayback()
        player.enqueue(packet)
        var output = [Float](repeating: 0, count: 400)
        precondition(!player.render(&output, count: 400))
        precondition(output.suffix(300).allSatisfy { abs($0 - 0.25) < 0.001 })
    }

    private static func testPlayback() {
        let player = ViewerPlayback()
        var out = [Float](repeating: 1, count: 6)
        for invalid in [Data(), Data([1]), Data([0, 1, 2]), Data(count: 4802)] {
            player.enqueue(invalid)
        }
        precondition(player.render(&out, count: 6) && out.allSatisfy { $0 == 0 })
        let pcm = Data([9, 0, 128, 255, 255, 0, 0, 255, 127]).dropFirst()
        player.enqueue(pcm)
        precondition(!player.render(&out, count: 6))
        precondition(out == [-1, -1 / 32768, 0, 32767 / 32768, 0, 0] as [Float])
        player.enqueue(Data(repeating: 1, count: 4800))
        player.enqueue(Data(repeating: 2, count: 4800))
        var block = [Float](repeating: -1, count: 3000)
        precondition(!player.render(&block, count: 3000))
        precondition(block.prefix(480).allSatisfy { $0 == 257 / 32768 })
        precondition(block[480..<2880].allSatisfy { $0 == 514 / 32768 })
        precondition(block.suffix(120).allSatisfy { $0 == 0 })
        player.enqueue(pcm)
        player.flush()
        precondition(player.render(&out, count: 6))
    }

    private static func makePair(_ rate: Int) throws -> (MacAudioEncoder, ViewerMicrophone) {
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1)!
        return (try MacAudioEncoder(rate: Double(rate), output: { _ in }, fail: { _ in }),
                try ViewerMicrophone(format: format) { _ in })
    }

    private static func feed(_ samples: [Float], mac: MacAudioEncoder, mic: ViewerMicrophone) {
        samples.withUnsafeBufferPointer { buffer in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: 1, mDataByteSize: UInt32(buffer.count * 4),
                mData: UnsafeMutableRawPointer(mutating: buffer.baseAddress!)
            ))
            mac.receive(&list)
            mic.receive(buffer.baseAddress!, count: buffer.count)
        }
    }

    private static func testConversion(_ rate: Int) throws {
        let (mac, mic) = try makePair(rate)
        let player = ViewerPlayback()
        var wave: [Float] = []
        var start = 0
        for index in 0..<100 {
            let end = start + (index.isMultiple(of: 2) ? rate / 200 : rate / 50 - rate / 200)
            let samples = (start..<end).map { Float(0.5 * sin(2 * Double.pi * 440 * Double($0) / Double(rate))) }
            start = end
            feed(samples, mac: mac, mic: mic)
            let fromMac = try mac.drain()
            let fromMic = try mic.drain()
            precondition(fromMac?.count == fromMic?.count)
            guard let packet = fromMac, let voice = fromMic else { continue }
            precondition((2...4800).contains(packet.count) && packet.count.isMultiple(of: 2))
            var out = [Float](repeating: 0, count: packet.count / 2)
            var decodedMic = out
            player.enqueue(packet)
            precondition(!player.render(&out, count: packet.count / 2))
            player.enqueue(voice)
            precondition(!player.render(&decodedMic, count: packet.count / 2))
            precondition(zip(out, decodedMic).allSatisfy { abs($0 - $1) < 0.001 })
            wave += out
        }
        let crossings = zip(wave, wave.dropFirst()).filter { $0 <= 0 && $1 > 0 }.count
        let rms = sqrt(wave.reduce(Float.zero) { $0 + $1 * $1 } / Float(wave.count))
        print("\(rate) Hz → \(wave.count) frames, \(crossings) cycles, RMS \(rms)")
        precondition((23_700...24_000).contains(wave.count))
        precondition((434...442).contains(crossings) && (0.345...0.36).contains(rms))
    }

    private static func testOverflow() throws {
        let (mac, mic) = try makePair(24_000)
        feed(Array(repeating: -0.5, count: 2000), mac: mac, mic: mic)
        feed(Array(repeating: 0.5, count: 1800), mac: mac, mic: mic)
        for packet in try [mac.drain(), mic.drain()] {
            precondition(packet?.count == 4800)
            let player = ViewerPlayback()
            player.enqueue(packet!)
            var out = [Float](repeating: 0, count: 2400)
            precondition(!player.render(&out, count: 2400))
            precondition(out.prefix(600).allSatisfy { abs($0 + 0.5) < 0.001 })
            precondition(out.suffix(1800).allSatisfy { abs($0 - 0.5) < 0.001 })
        }
        let empty = try [mac.drain(), mic.drain()]
        precondition(empty.allSatisfy { $0 == nil })
        mac.invalidate()
        do { _ = try mac.drain(); fatalError("Invalid format passed") } catch {}
    }

    private static func testDelivery() async throws {
        var received: [Int] = []
        let mac = try MacAudioEncoder(rate: 24_000, output: { received.append($0.count) },
                                      fail: { fatalError($0.localizedDescription) })
        let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
        let mic = try ViewerMicrophone(format: format) { received.append(try! $0.get().count) }
        for _ in 0..<200 {
            feed(Array(repeating: 0.25, count: 240), mac: mac, mic: mic)
        }
        for _ in 0..<100 where received.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        withExtendedLifetime((mac, mic)) { precondition(received == [4800, 4800]) }
    }
}
