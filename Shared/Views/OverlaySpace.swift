import CoreGraphics

/// Finds room over the picture between the controls a person must still reach.
enum OverlaySpace {
    enum Side { case top, bottom }

    /// The free gap nearest to `side` that is at least `height` tall. Only what
    /// crosses the centered column of `width` is in the way.
    static func gap(in area: CGRect, width: CGFloat, height: CGFloat, clear: [CGRect], from side: Side) -> CGRect? {
        let width = min(width, area.width)
        let column = CGRect(x: area.midX - width / 2, y: area.minY, width: width, height: area.height)
        var free = (top: area.minY, bottom: area.maxY)
        func fits() -> CGRect? {
            guard free.bottom > free.top, free.bottom - free.top >= height else { return nil }
            return CGRect(x: column.minX, y: free.top, width: width, height: free.bottom - free.top)
        }
        let taken = clear.filter { !$0.isEmpty && $0.intersects(column) }
        switch side {
        case .bottom:
            var edge = area.maxY
            for rect in taken.sorted(by: { $0.maxY > $1.maxY }) {
                free = (rect.maxY, edge)
                if let gap = fits() { return gap }
                edge = min(edge, rect.minY)
            }
            free = (area.minY, edge)
        case .top:
            var edge = area.minY
            for rect in taken.sorted(by: { $0.minY < $1.minY }) {
                free = (edge, rect.minY)
                if let gap = fits() { return gap }
                edge = max(edge, rect.maxY)
            }
            free = (edge, area.maxY)
        }
        return fits()
    }
}

/// The messages at the bottom of the picture, from top to bottom. The ones that
/// stay longest sit lowest, so that a short one never moves them.
enum BottomMessage: CaseIterable {
    case sharingEnd, notice, clipboardUndo, viewOnly

    struct Scene: Equatable {
        /// The hold card is up. It comes before every message.
        var held = false
        var picture = true
        /// A sheet that shows the same news, or that a tap here would disturb.
        var composing = false, companionOpen = false
        /// The Mac's owner blocks input, so Undo would be refused.
        var viewOnly = false
        /// The picture stays here when the companion moves to a different viewer.
        var moved = false

        var showsHandoff: Bool { picture && !held && !composing && !companionOpen }
        var canAct: Bool { picture && !held && !viewOnly && !moved && !composing }
    }

    static func shown(_ wanted: Set<Self>, in scene: Scene) -> [Self] {
        guard !scene.held else { return [] }
        return allCases.filter { message in
            guard wanted.contains(message) else { return false }
            return switch message {
            case .sharingEnd: true
            case .notice: !scene.companionOpen
            case .clipboardUndo: scene.canAct
            case .viewOnly: scene.picture
            }
        }
    }

    /// What to try when not everything fits. Undo has a button, so it goes last.
    static func fallbacks(_ shown: [Self]) -> [[Self]] {
        var left = shown, steps = [shown]
        for message in [Self.viewOnly, .notice, .sharingEnd, .clipboardUndo] where left.contains(message) {
            left.removeAll { $0 == message }
            steps.append(left)
        }
        return steps
    }
}

#if canImport(SwiftUI)
import SwiftUI

/// Where the controls that no message may cover are, in window coordinates.
struct ClearOfMessages: PreferenceKey {
    static let defaultValue: [CGRect] = []
    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) { value += nextValue() }
}

private struct NarrationFrameKey: EnvironmentKey {
    static let defaultValue = CGRect.zero
}

extension EnvironmentValues {
    /// The narration panel floats over every screen, so the screens make room.
    var narrationFrame: CGRect {
        get { self[NarrationFrameKey.self] }
        set { self[NarrationFrameKey.self] = newValue }
    }
}

extension View {
    /// Messages and the narration panel stay off this view.
    func keepsClear(_ active: Bool = true) -> some View {
        background {
            if active {
                GeometryReader { Color.clear.preference(key: ClearOfMessages.self, value: [$0.frame(in: .global)]) }
            }
        }
    }

    /// For a card with buttons over the picture. Without it, a tap that misses
    /// a button goes through the card and clicks on the Mac.
    func keepsTouches() -> some View {
        background {
            Color.clear.contentShape(Rectangle()).onTapGesture {}.accessibilityHidden(true)
        }
    }

    /// For what is hidden, which nothing has to avoid.
    func dropsClear(_ dropped: Bool) -> some View {
        transformPreference(ClearOfMessages.self) { if dropped { $0 = [] } }
    }
}

/// Places its content in the lowest gap that holds it.
struct InFreeSpace<Content: View>: View {
    let clear: [CGRect]
    var width = CGFloat.infinity
    /// Where it goes when no gap is large enough.
    var fallback = OverlaySpace.Side.bottom
    @ViewBuilder let content: Content
    @State private var height: CGFloat = 0

    var body: some View {
        GeometryReader { space in
            let area = space.frame(in: .global)
            let gap = OverlaySpace.gap(in: area, width: width, height: height, clear: clear, from: .bottom)
            let bottom = gap?.maxY ?? (fallback == .bottom ? area.maxY : area.minY + height)
            content
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
                .frame(width: area.width, height: area.height, alignment: .bottom)
                .offset(y: bottom - area.maxY)
        }
    }
}
#endif
