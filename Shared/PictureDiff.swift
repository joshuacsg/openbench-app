import CoreGraphics
import Foundation

/// Compare two still pictures of the same screen. Nothing here knows what
/// happened between them, so callers must never describe it as a history.
enum PictureDiff: Equatable, Sendable {
    /// No area passed the threshold. This is not proof that nothing changed.
    case same
    /// Changed areas in unit coordinates, origin at the top left.
    case regions([CGRect])
    /// The pictures don't line up, so outlines would be meaningless.
    case layoutChanged

    static let maxRegions = 12

    /// Mean absolute difference over an 8 x 8 block, in 0...255 steps. Video
    /// compression stays well below these. Colour is coarser in 4:2:0 video,
    /// so it needs more, but a green light turning red must still count.
    private static let brightness: Float = 5
    private static let colour: Float = 9

    static func compare(_ before: CGImage, _ now: CGImage) -> PictureDiff {
        guard before.width == now.width, before.height == now.height,
              let a = Sample(before), let b = Sample(now) else { return .layoutChanged }
        return compare(a, b)
    }

    private static func compare(_ a: Sample, _ b: Sample) -> PictureDiff {
        // 4 x 4 cells, judged in overlapping 2 x 2 groups. A small change that
        // straddles a block edge is not averaged away.
        let columns = a.width / 4, rows = a.height / 4
        guard columns > 1, rows > 1 else { return .layoutChanged }
        var score = [Float](repeating: 0, count: columns * rows)
        for row in 0..<rows {
            for column in 0..<columns {
                var light: Float = 0, red: Float = 0, blue: Float = 0
                for y in (row * 4)..<(row * 4 + 4) {
                    for x in (column * 4)..<(column * 4 + 4) {
                        let i = y * a.width + x
                        light += abs(a.luma[i] - b.luma[i])
                        red += a.red[i] - b.red[i]
                        blue += a.blue[i] - b.blue[i]
                    }
                }
                // Signed sums cancel the ringing that compression adds to colour.
                score[row * columns + column] = max(light / brightness, (abs(red) + abs(blue)) / colour) / 16
            }
        }
        var changed = [Bool](repeating: false, count: score.count)
        for row in 0..<(rows - 1) {
            for column in 0..<(columns - 1) {
                let i = row * columns + column
                let block = [i, i + 1, i + columns, i + columns + 1]
                guard block.reduce(0, { $0 + score[$1] }) >= 4 else { continue }
                for cell in block where score[cell] >= 0.5 { changed[cell] = true }
            }
        }
        let count = changed.lazy.filter { $0 }.count
        if count == 0 { return .same }
        if Double(count) > 0.6 * Double(changed.count) || shifted(a, b) { return .layoutChanged }
        return .regions(outline(changed, columns: columns, rows: rows))
    }

    /// Scrolling or a moved canvas makes most text differ. If sliding one
    /// picture explains the difference, the views no longer align.
    private static func shifted(_ a: Sample, _ b: Sample) -> Bool {
        func difference(_ dx: Int, _ dy: Int) -> Float {
            var total: Float = 0, count: Float = 0
            // Leave the edges out. Menu bars and docks stay put while scrolling.
            for y in stride(from: max(12, 12 + dy), to: min(a.height - 12, a.height - 12 + dy), by: dy == 0 ? 3 : 1) {
                for x in stride(from: max(8, 8 + dx), to: min(a.width - 8, a.width - 8 + dx), by: dx == 0 ? 5 : 1) {
                    total += abs(a.luma[(y - dy) * a.width + x - dx] - b.luma[y * a.width + x])
                    count += 1
                }
            }
            return count > 0 ? total / count : .infinity
        }
        let still = difference(0, 0)
        guard still > 1.5 else { return false }
        for step in 1...(min(a.width, a.height) / 3) {
            for sign in [-step, step] where min(difference(0, sign), difference(sign, 0)) < still * 0.35 { return true }
        }
        return false
    }

    private static func outline(_ changed: [Bool], columns: Int, rows: Int) -> [CGRect] {
        var open = changed
        var boxes: [(left: Int, top: Int, right: Int, bottom: Int)] = []
        for start in open.indices where open[start] {
            open[start] = false
            var stack = [start]
            var box = (left: columns, top: rows, right: 0, bottom: 0)
            while let cell = stack.popLast() {
                let x = cell % columns, y = cell / columns
                box = (min(box.left, x), min(box.top, y), max(box.right, x + 1), max(box.bottom, y + 1))
                // Reach over a small gap, so one line of digits is one area.
                for ny in max(0, y - 2)...min(rows - 1, y + 2) {
                    for nx in max(0, x - 3)...min(columns - 1, x + 3) where open[ny * columns + nx] {
                        open[ny * columns + nx] = false
                        stack.append(ny * columns + nx)
                    }
                }
            }
            boxes.append(box)
        }
        func union(_ a: (left: Int, top: Int, right: Int, bottom: Int),
                   _ b: (left: Int, top: Int, right: Int, bottom: Int)) -> (left: Int, top: Int, right: Int, bottom: Int) {
            (min(a.left, b.left), min(a.top, b.top), max(a.right, b.right), max(a.bottom, b.bottom))
        }
        func area(_ box: (left: Int, top: Int, right: Int, bottom: Int)) -> Int {
            (box.right - box.left) * (box.bottom - box.top)
        }
        while boxes.count > 1 {
            var best: (cost: Int, first: Int, second: Int)?
            for i in boxes.indices {
                for j in boxes.indices where j > i {
                    let cost = area(union(boxes[i], boxes[j])) - area(boxes[i]) - area(boxes[j])
                    if cost < best?.cost ?? .max { best = (cost, i, j) }
                }
            }
            // Always join overlapping boxes, and the closest while there are too many.
            guard let best, best.cost < 0 || boxes.count > maxRegions else { break }
            boxes[best.first] = union(boxes[best.first], boxes[best.second])
            boxes.remove(at: best.second)
        }
        return boxes.sorted { ($0.top, $0.left) < ($1.top, $1.left) }.map { box in
            // One cell of air keeps the outline off the change itself.
            let left = max(0, box.left - 1), top = max(0, box.top - 1)
            let right = min(columns, box.right + 1), bottom = min(rows, box.bottom + 1)
            return CGRect(x: Double(left) / Double(columns), y: Double(top) / Double(rows),
                          width: Double(right - left) / Double(columns), height: Double(bottom - top) / Double(rows))
        }
    }

    /// The picture at 480 px on its long side, as brightness and colour.
    private struct Sample {
        let width: Int, height: Int
        var luma: [Float], red: [Float], blue: [Float]

        init?(_ image: CGImage) {
            let scale = min(1, 480 / Double(max(image.width, image.height, 1)))
            let width = Int((Double(image.width) * scale).rounded()), height = Int((Double(image.height) * scale).rounded())
            guard width >= 8, height >= 8, let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let data = context.data else { return nil }
            self.width = width
            self.height = height
            let count = width * height
            luma = .init(repeating: 0, count: count)
            red = luma
            blue = luma
            let bytes = data.assumingMemoryBound(to: UInt8.self)
            for i in 0..<count {
                let r = Float(bytes[i * 4]), g = Float(bytes[i * 4 + 1]), b = Float(bytes[i * 4 + 2])
                let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
                luma[i] = y
                red[i] = r - y
                blue[i] = b - y
            }
        }
    }
}
