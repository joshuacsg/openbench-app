import CoreGraphics
import CoreMedia
import CoreText
import CoreVideo
import Foundation
import VideoToolbox

// Synthetic dashboards only. Every picture goes through a real HEVC encoder
// and decoder first, because compression noise is what must not be outlined.

private struct Random: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private func check(_ status: OSStatus, line: UInt = #line) {
    precondition(status == noErr, "VideoToolbox error \(status) at line \(line)")
}

private func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: 1) }

/// Eight cards of numbers, lights, bars and a line chart. `slots` are the
/// 24 x 24 px or larger places a change may happen, in top-left pixels.
private struct Dashboard {
    enum Slot { case number(CGRect, Int), light(CGRect, Int), bar(CGRect, Double) }
    static let size = CGSize(width: 1920, height: 1080)
    var dark: Bool
    var slots: [Slot] = []
    var curve: [Double] = []

    init(_ random: inout Random) {
        dark = Bool.random(using: &random)
        for index in 0..<8 {
            let x = 40 + CGFloat(index % 4) * 465, y = 90 + CGFloat(index / 4) * 330
            slots.append(.number(CGRect(x: x + 24, y: y + 60, width: 190, height: 54), .random(in: 1000...9999, using: &random)))
            slots.append(.light(CGRect(x: x + 370, y: y + 24, width: 24, height: 24), .random(in: 0...2, using: &random)))
            slots.append(.bar(CGRect(x: x + 24, y: y + 200, width: 380, height: 26), .random(in: 0.1...0.9, using: &random)))
        }
        curve = (0..<60).map { _ in .random(in: 0...1, using: &random) }
    }

    /// Change one slot and return the rectangle whose pixels differ.
    mutating func change(_ index: Int, _ random: inout Random) -> CGRect {
        switch slots[index] {
        case .number(let rect, let value):
            var next = value
            while String(next).last == String(value).last || next / 100 == value / 100 { next = .random(in: 1000...9999, using: &random) }
            slots[index] = .number(rect, next)
            return rect
        case .light(let rect, let state):
            slots[index] = .light(rect, (state + 1) % 3)
            return rect
        case .bar(let rect, let value):
            let next = value > 0.5 ? value - 0.2 : value + 0.2
            slots[index] = .bar(rect, next)
            let low = min(value, next)
            return CGRect(x: rect.minX + rect.width * low, y: rect.minY, width: rect.width * 0.2, height: rect.height)
        }
    }

    func draw(size: CGSize = Dashboard.size, scroll: CGFloat = 0) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        check(CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA,
                                  [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer))
        let pixels = buffer!
        check(CVPixelBufferLockBaseAddress(pixels, []))
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        let context = CGContext(data: CVPixelBufferGetBaseAddress(pixels), width: Int(size.width), height: Int(size.height),
                                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixels),
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        let ink = dark ? rgb(0.92, 0.93, 0.95) : rgb(0.1, 0.11, 0.13)
        context.setFillColor(dark ? rgb(0.09, 0.1, 0.12) : rgb(0.95, 0.95, 0.97))
        context.fill(CGRect(origin: .zero, size: size))
        context.scaleBy(x: size.width / Self.size.width, y: size.height / Self.size.height)
        // Core Graphics counts from the bottom, the slots from the top.
        func flip(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: Self.size.height - r.maxY + scroll, width: r.width, height: r.height) }
        func text(_ string: String, at point: CGPoint, size: CGFloat) {
            let font = CTFontCreateWithName("Helvetica" as CFString, size, nil)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): ink]))
            context.textPosition = CGPoint(x: point.x, y: Self.size.height - point.y + scroll)
            CTLineDraw(line, context)
        }
        text("Operations overview", at: CGPoint(x: 40, y: 60), size: 34)
        for index in 0..<8 {
            let card = CGRect(x: 40 + CGFloat(index % 4) * 465, y: 90 + CGFloat(index / 4) * 330, width: 430, height: 300)
            context.setFillColor(dark ? rgb(0.15, 0.16, 0.19) : rgb(1, 1, 1))
            context.fill(flip(card))
            text("Queue \(index + 1) depth", at: CGPoint(x: card.minX + 24, y: card.minY + 44), size: 20)
            text("Updated by the generator, small print 0123456789", at: CGPoint(x: card.minX + 24, y: card.minY + 276), size: 13)
        }
        for slot in slots {
            switch slot {
            case .number(let r, let value): text(String(value), at: CGPoint(x: r.minX, y: r.maxY - 8), size: 56)
            case .light(let r, let state):
                context.setFillColor([rgb(0.16, 0.7, 0.32), rgb(0.95, 0.65, 0.1), rgb(0.86, 0.2, 0.2)][state])
                context.fillEllipse(in: flip(r))
            case .bar(let r, let value):
                context.setFillColor(dark ? rgb(0.25, 0.26, 0.3) : rgb(0.88, 0.89, 0.92))
                context.fill(flip(r))
                context.setFillColor(rgb(0.2, 0.45, 0.9))
                context.fill(flip(CGRect(x: r.minX, y: r.minY, width: r.width * value, height: r.height)))
            }
        }
        context.setStrokeColor(rgb(0.4, 0.35, 0.85))
        context.setLineWidth(3)
        for (index, value) in curve.enumerated() {
            let point = CGPoint(x: 60 + CGFloat(index) * 30, y: Self.size.height - 1040 + CGFloat(value) * 260 + scroll)
            if index == 0 { context.move(to: point) } else { context.addLine(to: point) }
        }
        context.strokePath()
        return pixels
    }
}

private final class Box<Value>: @unchecked Sendable {
    var value: Value
    init(_ value: Value) { self.value = value }
}

/// Encode one keyframe at a typical stream bitrate and decode it again.
private func transmit(_ picture: CVPixelBuffer, kbps: Int) -> CGImage {
    let width = Int32(CVPixelBufferGetWidth(picture)), height = Int32(CVPixelBufferGetHeight(picture))
    var encoder: VTCompressionSession?
    check(VTCompressionSessionCreate(allocator: nil, width: width, height: height, codecType: kCMVideoCodecType_HEVC,
        encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
        outputCallback: nil, refcon: nil, compressionSessionOut: &encoder))
    let session = encoder!
    defer { VTCompressionSessionInvalidate(session) }
    for (key, value) in [(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue as CFTypeRef),
                         (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse),
                         (kVTCompressionPropertyKey_ExpectedFrameRate, 30 as CFNumber),
                         (kVTCompressionPropertyKey_AverageBitRate, (kbps * 1000) as CFNumber)] {
        check(VTSessionSetProperty(session, key: key, value: value))
    }
    let encoded = Box<CMSampleBuffer?>(nil)
    check(VTCompressionSessionEncodeFrame(session, imageBuffer: picture, presentationTimeStamp: .zero,
        duration: CMTime(value: 1, timescale: 30), frameProperties: nil, infoFlagsOut: nil) { status, _, sample in
            check(status)
            encoded.value = sample
        })
    check(VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid))
    let sample = encoded.value!
    var decoder: VTDecompressionSession?
    check(VTDecompressionSessionCreate(allocator: nil, formatDescription: sample.formatDescription!, decoderSpecification: nil,
        imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA] as CFDictionary,
        outputCallback: nil, decompressionSessionOut: &decoder))
    defer { VTDecompressionSessionInvalidate(decoder!) }
    let decoded = Box<CGImage?>(nil)
    check(VTDecompressionSessionDecodeFrame(decoder!, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, buffer, _, _ in
        check(status)
        check(VTCreateCGImageFromCVPixelBuffer(buffer!, options: nil, imageOut: &decoded.value))
    })
    check(VTDecompressionSessionWaitForAsynchronousFrames(decoder!))
    return decoded.value!
}

@main
private enum PictureDiffTests {
    static func main() {
        var random = Random(state: 22)
        var changes = 0, outlined = 0, stray = 0, falseOutlines = 0, slowest = 0.0
        for round in 0..<50 {
            var board = Dashboard(&random)
            // The two pictures are never compressed equally well.
            let first = transmit(board.draw(), kbps: 5_000)
            let again = transmit(board.draw(), kbps: [2_500, 5_000, 12_000][round % 3])
            if PictureDiff.compare(first, again) != .same { falseOutlines += 1; print("round \(round): unchanged pair gave \(PictureDiff.compare(first, again))") }

            let picks = Array(board.slots.indices.shuffled(using: &random).prefix(.random(in: 1...6, using: &random)))
            let known = picks.map { board.change($0, &random) }
            let second = transmit(board.draw(), kbps: [5_000, 2_500, 12_000][round % 3])
            let start = ProcessInfo.processInfo.systemUptime
            let result = PictureDiff.compare(first, second)
            slowest = max(slowest, ProcessInfo.processInfo.systemUptime - start)
            changes += known.count
            guard case .regions(let found) = result else {
                print("round \(round): expected outlines, got \(result)")
                continue
            }
            precondition(found.count <= PictureDiff.maxRegions)
            precondition(found.allSatisfy { CGRect(x: 0, y: 0, width: 1, height: 1).insetBy(dx: -1e-9, dy: -1e-9).contains($0) })
            let pixels = found.map { CGRect(x: $0.minX * 1920, y: $0.minY * 1080, width: $0.width * 1920, height: $0.height * 1080) }
            for (rect, slot) in zip(known, picks) {
                if pixels.contains(where: { $0.contains(CGPoint(x: rect.midX, y: rect.midY)) || $0.intersection(rect).width * $0.intersection(rect).height > 0.4 * rect.width * rect.height }) { outlined += 1 }
                else { print("round \(round): missed \(board.slots[slot]) at \(rect)") }
            }
            for box in pixels where !known.contains(where: { $0.insetBy(dx: -8, dy: -8).intersects(box) }) {
                stray += 1
                print("round \(round): stray outline \(box), known \(known)")
            }
        }
        print("Outlined \(outlined) of \(changes) known changes, \(stray) stray outlines, \(falseOutlines) of 50 unchanged pairs outlined, slowest comparison \(Int(slowest * 1000)) ms")
        fflush(nil)
        precondition(Double(outlined) >= 0.95 * Double(changes) && falseOutlines == 0 && stray == 0)

        // Pictures that don't line up never get outlines.
        let board = Dashboard(&random), other = Dashboard(&random)
        let reference = transmit(board.draw(), kbps: 5_000)
        let sizes = [CGSize(width: 1280, height: 720), CGSize(width: 1080, height: 1920), CGSize(width: 1920, height: 1200)]
        for size in sizes {
            precondition(PictureDiff.compare(reference, transmit(board.draw(size: size), kbps: 5_000)) == .layoutChanged)
        }
        for scroll in [CGFloat(24), -60, 200] {
            let moved = PictureDiff.compare(reference, transmit(board.draw(scroll: scroll), kbps: 5_000))
            precondition(moved == .layoutChanged, "Scrolled by \(scroll) px: \(moved)")
        }
        var inverted = other
        inverted.dark = !board.dark
        precondition(PictureDiff.compare(reference, transmit(inverted.draw(), kbps: 5_000)) == .layoutChanged)
        print("Size changes, scrolling and a different screen all report Layout changed")
    }
}
