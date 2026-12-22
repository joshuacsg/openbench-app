// Draws the scrolling page: raw 8-bit luma, 2560 pixels wide.
import AppKit
let w = 2560, h = 12_000
let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
context.setFillColor(gray: 1, alpha: 1)
context.fill(CGRect(x: 0, y: 0, width: w, height: h))
NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
let words = """
latency encoder bitrate stream picture window display keyboard request answer packet network server client column \
value total review change commit branch merge record field update number result error warning detail summary motion
""".split(separator: " ")
var random = UInt64(17)
func next(_ n: Int) -> Int { random = random &* 6364136223846793005 &+ 1442695040888963407; return Int(random >> 33) % n }
let fonts = [NSFont.systemFont(ofSize: 26), NSFont.monospacedSystemFont(ofSize: 24, weight: .regular)]
var y = h - 40
var line = 0
while y > 0 {
    let code = (line / 24) % 2 == 1
    for (x, limit) in [(40, 1500), (1640, 860)] {
        var text = code ? String(repeating: "    ", count: next(4)) : ""
        while (text as NSString).size(withAttributes: [.font: fonts[code ? 1 : 0]]).width < CGFloat(limit) - 200 {
            text += words[next(words.count)] + (next(6) == 0 ? ", " : code && next(4) == 0 ? "(\(next(900)));" : " ")
        }
        (text as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: [.font: fonts[code ? 1 : 0], .foregroundColor: NSColor.black])
    }
    y -= 40
    line += 1
}
try Data(bytes: context.data!, count: w * h).write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
