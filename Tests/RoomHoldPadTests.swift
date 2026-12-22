import SwiftUI

/// Draws the real container off screen with a flat colour for each part. A
/// part that is covered or pushed out loses pixels.
@main
private enum RoomHoldPadTests {
    @MainActor static func main() {
        // The space under the control bar: an 11-inch iPad both ways, above a
        // docked keyboard, and a phone with collapsed controls.
        let cases: [(CGSize, bar: CGSize, inset: CGFloat)] = [
            (CGSize(width: 1178, height: 768), CGSize(width: 430, height: 50), 0),
            (CGSize(width: 818, height: 1128), CGSize(width: 430, height: 50), 8),
            (CGSize(width: 1178, height: 360), CGSize(width: 430, height: 50), 0),
            (CGSize(width: 1178, height: 768), CGSize(width: 640, height: 210), 0), // Largest text.
            (CGSize(width: 377, height: 740), CGSize(width: 350, height: 96), 60)
        ]
        for (size, bar, inset) in cases {
            let held = draw(size, bar: bar, inset: inset, held: true)
            let whole = Int(bar.width * bar.height)
            precondition(held.bar == whole, "\(size): \(held.bar) of \(whole) bar pixels visible")
            let rest = size.height - bar.height - inset - 8
            let preview = Int(size.width) * Int(rest * 0.55)
            precondition(abs(held.preview - preview) <= Int(size.width) * 2,
                         "\(size): \(held.preview) of \(preview) preview pixels visible")
            precondition(held.pad >= Int(size.width) * 100, "\(size): the pad is too small")
            let free = draw(size, bar: bar, inset: inset, held: false)
            precondition(free.bar == 0 && free.preview == 0 && free.pad == Int(size.width) * Int(size.height),
                         "\(size): the pad must fill the space without a hold")
        }
        print("Bar, preview and pad fully visible in \(cases.count) sizes")
    }

    @MainActor private static func draw(_ size: CGSize, bar: CGSize, inset: CGFloat,
                                        held: Bool) -> (bar: Int, preview: Int, pad: Int) {
        let renderer = ImageRenderer(content: RoomHoldPad(held: held, barInset: inset) {
            Color(.sRGB, red: 1, green: 0, blue: 0).frame(width: bar.width, height: bar.height)
        } preview: {
            Color(.sRGB, red: 0, green: 1, blue: 0)
        } pad: {
            Color(.sRGB, red: 0, green: 0, blue: 1)
        }.frame(width: size.width, height: size.height))
        renderer.scale = 1
        let width = Int(size.width), height = Int(size.height)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        guard let image = renderer.cgImage, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            preconditionFailure("Could not draw \(size)")
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var counts = [0, 0, 0]
        for pixel in stride(from: 0, to: bytes.count, by: 4) {
            for part in 0..<3 where bytes[pixel + part] > 200 { counts[part] += 1 }
        }
        return (counts[0], counts[1], counts[2])
    }
}
