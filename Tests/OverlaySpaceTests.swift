import CoreGraphics

@main
enum OverlaySpaceTests {
    static func main() {
        let gaps = placement()
        let scenes = messages()
        print("Overlay placement passed \(gaps) layouts, and \(scenes) message combinations")
    }

    /// Safe areas of an iPhone SE, a large phone and an iPad, both ways up.
    static let screens = [CGSize(width: 320, height: 548), CGSize(width: 375, height: 647), CGSize(width: 667, height: 375),
                          CGSize(width: 430, height: 839), CGSize(width: 844, height: 369), CGSize(width: 1024, height: 1322),
                          CGSize(width: 1366, height: 980)]

    static func placement() -> Int {
        var checked = 0
        for size in screens {
            let area = CGRect(x: 0, y: 20, width: size.width, height: size.height)
            func bottom(_ width: CGFloat, _ height: CGFloat, lift: CGFloat = 0) -> CGRect {
                CGRect(x: area.midX - width / 2, y: area.maxY - lift - height, width: width, height: height)
            }
            let card = bottom(min(328, size.width - 32), 180, lift: 16)
            let selection = bottom(min(460, size.width) - 24, 230, lift: 12)
            let files = bottom(size.width - 24, 70, lift: 14)
            let pad = CGRect(x: area.maxX - 80 - 156, y: area.maxY - 16 - 204, width: 156, height: 204)
            let nudge = CGRect(x: area.maxX - 24 - 104, y: area.maxY - 16 - 44, width: 104, height: 44)
            let all = [card, selection, files, pad, nudge]
            for bits in 0..<(1 << all.count) {
                let clear = all.indices.filter { bits & (1 << $0) != 0 }.map { all[$0] } + [.zero]
                for (width, height) in [(CGFloat(464), CGFloat(68)), (464, 190), (444, 86), (640, 56), (.infinity, 100)] {
                    for side in [OverlaySpace.Side.top, .bottom] {
                        checked += 1
                        guard let gap = OverlaySpace.gap(in: area, width: width, height: height, clear: clear, from: side) else {
                            // Only when no free stretch is tall enough.
                            let column = CGRect(x: area.midX - min(width, size.width) / 2, y: 0, width: min(width, size.width), height: 2000)
                            let taken = clear.filter { !$0.isEmpty && $0.intersects(column) }
                            for y in stride(from: area.minY, through: area.maxY - height, by: 1) {
                                let place = CGRect(x: column.minX, y: y, width: column.width, height: height)
                                precondition(taken.contains { $0.intersects(place) }, "missed room at \(y) in \(size)")
                            }
                            continue
                        }
                        precondition(gap.height >= height && area.contains(gap), "\(gap)")
                        precondition(!clear.contains { !$0.isEmpty && $0.intersects(gap) }, "\(gap) covers \(clear)")
                        // Messages stay at their edge while nothing is there.
                        if bits == 0 { precondition(gap.maxY == area.maxY && gap.minY == area.minY) }
                    }
                }
            }
            // The recording panel goes right above a hold card that leaves room for it.
            let above = OverlaySpace.gap(in: area, width: 444, height: 86, clear: [card], from: .bottom)
            precondition(above?.maxY == card.minY, "Stop has no place above the card in \(size)")
        }
        // A corner button beside the message column moves nothing on an iPad.
        let iPad = CGRect(x: 0, y: 0, width: 1024, height: 1322)
        let corner = CGRect(x: 900, y: 1270, width: 104, height: 44)
        precondition(OverlaySpace.gap(in: iPad, width: 464, height: 68, clear: [corner], from: .bottom) == CGRect(x: 280, y: 0, width: 464, height: 1322))
        // The gap below a picture's own controls is used when it is tall enough.
        let picture = CGRect(x: 0, y: 300, width: 1024, height: 44)
        precondition(OverlaySpace.gap(in: iPad, width: 464, height: 68, clear: [picture], from: .bottom)?.minY == 344)
        precondition(OverlaySpace.gap(in: iPad, width: 464, height: 68, clear: [picture], from: .top)?.maxY == 300)
        precondition(OverlaySpace.gap(in: iPad, width: 464, height: 68, clear: [iPad], from: .top) == nil)
        precondition(OverlaySpace.gap(in: .zero, width: 464, height: 0, clear: [], from: .bottom) == nil)
        return checked
    }

    static func messages() -> Int {
        let all = BottomMessage.allCases
        var checked = 0
        for wantedBits in 0..<(1 << all.count) {
            let wanted = Set(all.indices.filter { wantedBits & (1 << $0) != 0 }.map { all[$0] })
            for bits in 0..<64 {
                let scene = BottomMessage.Scene(held: bits & 1 != 0, picture: bits & 2 != 0, composing: bits & 4 != 0,
                                                companionOpen: bits & 8 != 0, viewOnly: bits & 16 != 0, moved: bits & 32 != 0)
                precondition(scene.showsHandoff == (scene.picture && !scene.held && !scene.composing && !scene.companionOpen))
                if scene.held || scene.moved { precondition(!scene.canAct) }
                let shown = BottomMessage.shown(wanted, in: scene)
                precondition(shown == all.filter(shown.contains) && wanted.isSuperset(of: shown), "order \(shown)")
                if scene.held {
                    precondition(shown.isEmpty, "\(shown) over the hold card")
                } else {
                    precondition(shown.contains(.sharingEnd) == wanted.contains(.sharingEnd))
                    precondition(shown.contains(.notice) == (wanted.contains(.notice) && !scene.companionOpen))
                    precondition(shown.contains(.viewOnly) == (wanted.contains(.viewOnly) && scene.picture))
                    // An Undo that would be refused is not offered.
                    precondition(shown.contains(.clipboardUndo)
                                 == (wanted.contains(.clipboardUndo) && scene.picture && !scene.composing && !scene.viewOnly && !scene.moved))
                }
                let steps = BottomMessage.fallbacks(shown)
                precondition(steps.first == shown && steps.last == [] && steps.count == shown.count + 1)
                precondition(Set(steps).count == steps.count)
                for (more, fewer) in zip(steps, steps.dropFirst()) {
                    precondition(fewer.count == more.count - 1 && more.filter(fewer.contains) == fewer)
                    precondition(!more.contains(.clipboardUndo) || more.count == 1 || fewer.contains(.clipboardUndo))
                }
                checked += 1
            }
        }
        return checked
    }
}
