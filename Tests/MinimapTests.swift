import CoreGraphics
import Foundation

@main
struct MinimapTests {
    static func main() {
        let sizes = [
            CGSize.zero, CGSize(width: 165, height: 70), CGSize(width: 344, height: 100),
            CGSize(width: 300, height: 184), CGSize(width: 410, height: 188),
            CGSize(width: 391, height: 460), CGSize(width: 744, height: 258),
            CGSize(width: 1024, height: 1366)
        ]
        let canvases = [
            CGSize.zero, CGSize(width: 640, height: 360), CGSize(width: 480, height: 1440),
            CGSize(width: 4480, height: 920), CGSize(width: 1440, height: 900)
        ]
        for bounds in sizes {
            for canvas in canvases {
                let layout = MinimapLayout(bounds: bounds, canvas: canvas)
                precondition(layout.panel.width <= bounds.width && layout.panel.height <= bounds.height)
                precondition(layout.picture.width <= layout.panel.width && layout.picture.height <= layout.panel.height)
                if layout.compact {
                    precondition(layout.picture == .zero)
                } else if canvas != .zero {
                    let ratio = layout.picture.width / layout.picture.height
                    precondition(abs(ratio - canvas.width / canvas.height) < 0.0001)
                }
                for x in [-1e3, 0.0, 130.0, 1e4] {
                    for y in [-1e3, 0.0, 130.0, 1e4] {
                        let p = layout.clamp(CGPoint(x: x, y: y))
                        precondition(p.x >= layout.panel.width / 2 && p.y >= layout.panel.height / 2)
                        precondition(p.x + layout.panel.width / 2 <= bounds.width + 0.0001)
                        precondition(p.y + layout.panel.height / 2 <= bounds.height + 0.0001)
                    }
                }
            }
        }
        print("Minimap size, aspect fit and 640 drag bounds passed")
    }
}
