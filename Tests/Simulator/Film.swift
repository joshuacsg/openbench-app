// Counts the frames of a film, and the ones that are mostly magenta.
// Usage: swift Film.swift FILE
import AVFoundation

let asset = AVURLAsset(url: URL(fileURLWithPath: CommandLine.arguments[1]))
guard let track = try await asset.loadTracks(withMediaType: .video).first else { print("0 0"); exit(0) }
let reader = try AVAssetReader(asset: asset)
let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
reader.add(output)
reader.startReading()
var frames = 0, magenta = 0
while let sample = output.copyNextSampleBuffer() {
    guard let picture = CMSampleBufferGetImageBuffer(sample) else { continue }
    CVPixelBufferLockBaseAddress(picture, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(picture, .readOnly) }
    let row = CVPixelBufferGetBytesPerRow(picture), bytes = CVPixelBufferGetBaseAddress(picture)!.assumingMemoryBound(to: UInt8.self)
    var hits = 0, looked = 0
    for y in stride(from: 4, to: CVPixelBufferGetHeight(picture), by: 16) {
        for x in stride(from: 4, to: CVPixelBufferGetWidth(picture), by: 16) {
            let dot = bytes + y * row + x * 4
            looked += 1
            if dot[0] > 180, dot[1] < 80, dot[2] > 180 { hits += 1 }
        }
    }
    frames += 1
    if hits * 4 > looked { magenta += 1 }
}
guard reader.status == .completed else { fatalError("\(String(describing: reader.error))") }
print(frames, magenta)
