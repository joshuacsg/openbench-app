import Foundation
import CoreGraphics

@main
struct InputDeckTests {
    static func main() {
        for size in [CGSize(width: 302, height: 385), CGSize(width: 393, height: 681),
                     CGSize(width: 744, height: 250), CGSize(width: 1024, height: 884),
                     CGSize(width: 730, height: 70), CGSize(width: 304, height: 100)] {
            for pad: CGFloat? in [nil, 90, 186, 500] {
                for keys: CGFloat? in [nil, 165, 244, 420] {
                    let deck = InputDeckGeometry(size: size, padHeight: pad, keysHeight: keys)
                    let handles = CGFloat([pad, keys].compactMap { $0 }.count) * InputDeckGeometry.handle
                    let stacked = deck.pad + deck.keys + handles
                    precondition(deck.pad <= pad ?? 0 && deck.keys <= keys ?? 0)
                    precondition(deck.video.width > 0 && deck.video.height > 0)
                    if deck.sideBySide {
                        precondition(stacked <= size.height && deck.video.height == size.height)
                        precondition(deck.video.width + deck.controlsWidth + 8 == size.width)
                    } else {
                        precondition(deck.video.height + stacked == size.height && deck.video.width == size.width)
                    }
                    if keys == nil && pad == nil { precondition(deck.video == size) }
                }
            }
        }
        print("Input deck geometry passed (96 cases)")
    }
}
