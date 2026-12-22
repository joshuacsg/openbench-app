import Foundation
import CoreGraphics

@main
struct InputDeckTests {
    static func main() {
        // FNV-1a over every value of every case.
        var checksum: UInt64 = 0xcbf2_9ce4_8422_2325
        for size in [CGSize(width: 302, height: 385), CGSize(width: 393, height: 681),
                     CGSize(width: 744, height: 250), CGSize(width: 1024, height: 884),
                     CGSize(width: 730, height: 70), CGSize(width: 304, height: 100)] {
            for pad: CGFloat? in [nil, 90, 186, 500] {
                for keys: CGFloat? in [nil, 165, 244, 420] {
                    let deck = InputDeckGeometry(size: size, padHeight: pad, keysHeight: keys)
                    precondition(deck.split == nil)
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
                    for value in [deck.video.width, deck.video.height, deck.controlsWidth, deck.pad, deck.keys,
                                  deck.sideBySide ? 1 : 0] {
                        checksum = (checksum ^ Double(value).bitPattern) &* 0x100_0000_01b3
                    }
                }
            }
        }
        // Recorded before the layout knew about folds. See docs/specs/B01.md.
        precondition(checksum == 0x19dd_7a39_6200_50d5, "a layout without a fold changed: \(String(checksum, radix: 16))")
        print("Input deck geometry passed (96 cases)")
        folds()
    }

    /// Synthetic folds. No device API is behind these.
    static func folds() {
        var cases = 0
        for size in [CGSize(width: 720, height: 680), CGSize(width: 680, height: 720), CGSize(width: 960, height: 700)] {
            let bounds = CGRect(origin: .zero, size: size)
            for vertical in [true, false] {
                for thickness: CGFloat in [0, 24] {
                    let fold = crease(size, vertical, at: ((vertical ? size.width : size.height) - thickness) / 2, thickness)
                    for (pad, keys) in [(nil, 244), (186, nil), (186, 244), (500, 420)] as [(CGFloat?, CGFloat?)] {
                        let deck = InputDeckGeometry(size: size, padHeight: pad, keysHeight: keys, division: fold)
                        guard let split = deck.split else { preconditionFailure("no split at \(fold) in \(size)") }
                        for side in [split.picture, split.controls] {
                            precondition(bounds.contains(side) && overlap(side, fold) == 0, "\(side) crosses \(fold)")
                        }
                        precondition(overlap(split.picture, split.controls) == 0 && split.picture.origin == .zero)
                        precondition(deck.video == split.picture.size && deck.controlsWidth == split.controls.width)
                        precondition(deck.sideBySide == vertical)
                        // The handles and both surfaces fit on their side.
                        let handles = CGFloat([pad, keys].compactMap(\.self).count) * InputDeckGeometry.handle
                        precondition(deck.pad + deck.keys + handles <= split.controls.height)
                        precondition(deck.pad <= pad ?? 0 && deck.keys <= keys ?? 0 && deck.pad + deck.keys > 0)
                        cases += 1
                    }
                    let whole = InputDeckGeometry(size: size, padHeight: nil, keysHeight: nil, division: fold)
                    precondition(whole.split == nil && whole.video == size, "a picture without controls was split")
                }
                // Off center. 160 points on the smaller side is the limit.
                let length = vertical ? size.width : size.height
                for (offset, splits) in [(160, true), (159, false), (length - 184, true), (length - 183, false)] as [(CGFloat, Bool)] {
                    unchangedUnless(splits, size, crease(size, vertical, at: offset, 24))
                    cases += 1
                }
            }
            for fold in [CGRect(x: size.width / 2, y: 0, width: 24, height: size.height + 40), // partly outside
                         bounds.offsetBy(dx: size.width, dy: 0), bounds, .null, .infinite, .zero,
                         CGRect(x: size.width / 2, y: 0, width: 24, height: size.height / 2), // doesn't cross
                         CGRect(x: CGFloat.nan, y: 0, width: 24, height: size.height)] {
                unchangedUnless(false, size, fold)
                cases += 1
            }
        }
        print("Input deck folds passed (\(cases) synthetic cases, not connected to a device API)")
    }

    static func crease(_ size: CGSize, _ vertical: Bool, at offset: CGFloat, _ thickness: CGFloat) -> CGRect {
        vertical ? CGRect(x: offset, y: 0, width: thickness, height: size.height)
            : CGRect(x: 0, y: offset, width: size.width, height: thickness)
    }

    static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        max(0, min(a.maxX, b.maxX) - max(a.minX, b.minX)) * max(0, min(a.maxY, b.maxY) - max(a.minY, b.minY))
    }

    static func unchangedUnless(_ splits: Bool, _ size: CGSize, _ fold: CGRect) {
        let deck = InputDeckGeometry(size: size, padHeight: 186, keysHeight: 244, division: fold)
        precondition((deck.split != nil) == splits, "\(fold) in \(size)")
        guard !splits else { return }
        let today = InputDeckGeometry(size: size, padHeight: 186, keysHeight: 244)
        precondition(deck.video == today.video && deck.controlsWidth == today.controlsWidth && deck.pad == today.pad
            && deck.keys == today.keys && deck.sideBySide == today.sideBySide, "\(fold) changed the layout")
    }
}
