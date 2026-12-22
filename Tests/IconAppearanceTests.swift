import CoreGraphics
import Foundation
import ImageIO

/// Checks the committed PNGs, so run it from the repository root.
@main
enum IconAppearanceTests {
    static let folder = URL(fileURLWithPath: "iOS/Assets.xcassets/AppIcon.appiconset", isDirectory: true)
    static let side = 1024

    struct Picture {
        let source: CGImage
        let pixels: [UInt8]
        func rgba(_ x: Int, _ y: Int) -> [UInt8] { Array(pixels[(y * side + x) * 4..<(y * side + x) * 4 + 4]) }
    }

    static func load(_ name: String) -> Picture {
        guard let file = CGImageSourceCreateWithURL(folder.appendingPathComponent(name) as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(file, 0, nil) else { fatalError("Unreadable \(name)") }
        precondition(image.width == side && image.height == side, "\(name) must be 1024 × 1024")
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        pixels.withUnsafeMutableBytes { bytes in
            let context = CGContext(data: bytes.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                    bytesPerRow: side * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        }
        return Picture(source: image, pixels: pixels)
    }

    static func opaque(_ image: CGImage) -> Bool {
        [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
    }

    /// Left, top, right and bottom edge of the mark.
    static func bounds(_ mask: [Bool]) -> [Int] {
        var box = [side, side, -1, -1]
        for y in 0..<side {
            for x in 0..<side where mask[y * side + x] {
                box = [min(box[0], x), min(box[1], y), max(box[2], x), max(box[3], y)]
            }
        }
        return box
    }

    static func main() throws {
        let light = load("AppIcon1024.png"), dark = load("AppIconDark1024.png"), tinted = load("AppIconTinted1024.png")
        for (x, y) in [(0, 0), (side - 1, 0), (0, side - 1), (side - 1, side - 1)] {
            precondition(dark.rgba(x, y)[3] == 0, "The dark icon needs a transparent background")
            precondition(tinted.rgba(x, y) == [0, 0, 0, 255])
        }
        precondition(opaque(tinted.source), "The tinted icon can't carry transparency")

        var masks = [[Bool]](repeating: [], count: 3)
        for index in 0..<side * side {
            let l = light.pixels[index * 4..<index * 4 + 4], t = tinted.pixels[index * 4..<index * 4 + 4]
            precondition(t.first == t.dropFirst().first && t.first == t.dropFirst(2).first, "The tinted icon must be gray")
            // The mark is the only near-white area of the purple artwork.
            masks[0].append(l.prefix(3).min()! > 180)
            masks[1].append(dark.pixels[index * 4 + 3] > 127)
            masks[2].append(t.first! > 100)
        }
        let box = bounds(masks[0])
        for (name, mask) in [("dark", masks[1]), ("tinted", masks[2])] {
            precondition(zip(bounds(mask), box).allSatisfy { abs($0 - $1) <= 2 }, "The \(name) mark moved")
            var both = 0, either = 0
            for (a, b) in zip(mask, masks[0]) {
                if a && b { both += 1 }
                if a || b { either += 1 }
            }
            let overlap = Double(both) / Double(either)
            precondition(overlap >= 0.99, "The \(name) mark overlaps by \(overlap)")
            print("\(name): bounds \(bounds(mask)) against \(box), overlap \(String(format: "%.4f", overlap))")
        }

        struct Contents: Decodable {
            struct Appearance: Decodable { let appearance, value: String }
            struct Entry: Decodable { let filename, size: String; let appearances: [Appearance]? }
            let images: [Entry]
        }
        let contents = try JSONDecoder().decode(Contents.self, from: Data(contentsOf: folder.appendingPathComponent("Contents.json")))
        let found = Dictionary(grouping: contents.images) { $0.appearances?.first?.value ?? "any" }
        precondition(contents.images.count == 3 && Set(found.keys) == ["any", "dark", "tinted"])
        precondition(found["any"]?.first?.filename == "AppIcon1024.png")
        precondition(found["dark"]?.first?.filename == "AppIconDark1024.png")
        precondition(found["tinted"]?.first?.filename == "AppIconTinted1024.png")
        print("Default, dark and tinted entries, transparency and grayscale passed")
    }
}
