import Foundation

/// Keep the floating controls inside the video view, including when the
/// keyboard shrinks it to a short strip. The preview always fits its canvas.
struct MinimapLayout {
    let bounds: CGSize
    let panel: CGSize
    let picture: CGSize
    let margin: CGFloat
    let compact: Bool

    init(bounds: CGSize, canvas: CGSize, avoiding obstacles: [CGRect] = []) {
        self.bounds = bounds
        let w = max(0, bounds.width)
        let h = max(0, bounds.height)
        let small = !obstacles.isEmpty
        margin = min(small ? 4 : 10, w / 20, h / 20)
        let usableHeight = max(0, h - 2 * margin)
        compact = small || usableHeight < 176
        let controlsHeight = min(usableHeight, small ? 44 : 48)
        var width = min(max(0, w - 2 * margin), compact ? 290 : min(286, max(196, w * 0.52)))
        if small {
            // The deck and trackpad can leave only 168 pt above them. Fit the
            // zoom row beside the thumb strip without shrinking its 44 pt keys.
            var widest: CGFloat = 0
            for y in [margin, h - margin - controlsHeight] {
                var left = width, right = width
                for rect in obstacles where rect.minY < y + controlsHeight + 4 && rect.maxY > y - 4 {
                    left = min(left, rect.minX - margin - 4)
                    right = min(right, w - margin - rect.maxX - 4)
                }
                widest = max(widest, left, right)
            }
            width = min(width, max(196, widest))
        }
        let room = max(0, width - 20)
        let maxHeight = min(170, max(0, usableHeight * 0.70 - 88))
        let aspect = canvas.width > 0 && canvas.height > 0 ? canvas.width / canvas.height : 16 / 9
        let height = compact ? 0 : min(room / aspect, maxHeight)
        picture = CGSize(width: min(room, height * aspect), height: height)
        panel = CGSize(width: width, height: compact ? controlsHeight : min(usableHeight, 88 + height))
    }

    func center(left: Bool, top: Bool) -> CGPoint {
        let x = margin + panel.width / 2
        let y = margin + panel.height / 2
        return CGPoint(x: left ? x : bounds.width - x, y: top ? y : bounds.height - y)
    }

    /// Without its picture the minimap also fits above an open nudge pad.
    static func fitting(bounds: CGSize, canvas: CGSize, avoiding taken: [CGRect]) -> MinimapLayout {
        let full = MinimapLayout(bounds: bounds, canvas: canvas)
        let corner = full.corner(left: false, top: false, avoiding: taken)
        return full.covered(corner, of: taken) == 0 ? full : MinimapLayout(bounds: bounds, canvas: canvas, avoiding: taken)
    }

    /// The wanted corner, or the first one that covers less of other controls.
    func corner(left: Bool, top: Bool, avoiding taken: [CGRect]) -> (left: Bool, top: Bool) {
        let corners = [(left: left, top: top), (!left, top), (left, !top), (!left, !top)]
        return corners.min { covered($0, of: taken) < covered($1, of: taken) } ?? (left, top)
    }

    private func covered(_ corner: (left: Bool, top: Bool), of taken: [CGRect]) -> CGFloat {
        let middle = center(left: corner.left, top: corner.top)
        let frame = CGRect(x: middle.x - panel.width / 2, y: middle.y - panel.height / 2,
                           width: panel.width, height: panel.height)
        return taken.reduce(0) { sum, rect in
            let shared = frame.intersection(rect)
            return shared.isNull ? sum : sum + shared.width * shared.height
        }
    }

    func clamp(_ point: CGPoint) -> CGPoint {
        let first = center(left: true, top: true)
        let last = center(left: false, top: false)
        return CGPoint(x: min(last.x, max(first.x, point.x)),
                       y: min(last.y, max(first.y, point.y)))
    }
}

#if canImport(UIKit)
import SwiftUI
import UIKit

/// Equatable, because each new picture redraws the overview, and rebuilding an
/// open menu loses the tap on its item.
private struct ZoomMenu: View, Equatable {
    let scale: CGFloat
    /// The action keeps the visible center, so it depends on these.
    let bounds: CGSize
    let canvas: CGSize
    let choose: (CGFloat) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.scale == rhs.scale && lhs.bounds == rhs.bounds && lhs.canvas == rhs.canvas
    }

    var body: some View {
        Menu {
            Button("Fit") { choose(1) }
            ForEach([CGFloat(1.5), 2, 3, 4, 5, 6], id: \.self) { scale in
                Button { choose(scale) } label: {
                    Text(scale, format: .percent)
                }
            }
        } label: {
            HStack(spacing: 3) {
                Text(scale, format: .percent.precision(.fractionLength(0)))
                    .font(.caption.monospacedDigit())
                Image(systemName: "chevron.down").font(.caption2)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
    }
}

struct MinimapView: View {
    let thumbnail: UIImage?
    let viewportScale: CGFloat
    let viewportOffset: CGPoint
    let viewBounds: CGSize
    let canvasSize: CGSize
    let onPanNormalized: (CGFloat, CGFloat) -> Void
    let onZoomChanged: (CGFloat) -> Void
    @Binding var isVisible: Bool
    @ObservedObject var assist: InputAssist
    var recall: ViewRecall?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var left = false
    @State private var top = false
    @GestureState private var translation = CGSize.zero

    var body: some View {
        GeometryReader { geo in
            let layout = MinimapLayout.fitting(bounds: geo.size, canvas: canvasSize, avoiding: assist.occupied)
            let corner = layout.corner(left: left, top: top, avoiding: assist.occupied)
            let home = layout.center(left: corner.left, top: corner.top)
            let position = layout.clamp(CGPoint(x: home.x + translation.width, y: home.y + translation.height))
            if layout.panel.width > 0, layout.panel.height > 0 {
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        if layout.compact {
                            zoom.padding(.leading, 8)
                        } else {
                            HStack(spacing: 6) {
                                Image(systemName: "line.3.horizontal")
                                Text("Minimap")
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                                Spacer(minLength: 0)
                            }
                            .font(.caption.weight(.medium))
                            .padding(.leading, 10)
                            .frame(height: 44)
                            .contentShape(Rectangle())
                            .gesture(drag(home: home, size: geo.size))
                        }
                        if layout.compact || viewportScale > 1.01 {
                            Button { onZoomChanged(1) } label: {
                                Image(systemName: "arrow.down.right.and.arrow.up.left")
                                    .frame(width: 44, height: 44).contentShape(Rectangle())
                            }
                            .accessibilityLabel("Fit entire display")
                            .disabled(viewportScale <= 1.01)
                        }
                        if let recall { ViewRecallMenu(recall: recall) }
                        Button { isVisible = false } label: {
                            Image(systemName: "xmark.circle.fill")
                                .frame(width: 44, height: 44).contentShape(Rectangle())
                        }
                        .accessibilityLabel("Close")
                    }
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.plain)
                    if !layout.compact {
                        preview(size: layout.picture)
                        HStack(spacing: 5) {
                            zoom
                            ZoomMenu(scale: viewportScale, bounds: viewBounds, canvas: canvasSize, choose: onZoomChanged)
                                .equatable()
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .frame(height: 44)
                        .padding(.horizontal, 10)
                    }
                }
                .frame(width: layout.panel.width, height: layout.panel.height)
                .foregroundStyle(.white)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 15))
                .keepsTouches()
                .overlay { RoundedRectangle(cornerRadius: 15).strokeBorder(.white.opacity(0.15)) }
                .environment(\.colorScheme, .dark)
                .shadow(color: .black.opacity(0.2), radius: 7, y: 3)
                .keepsClear()
                .position(position)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: home)
            }
        }
    }

    private var zoom: some View {
        Slider(value: Binding(get: { viewportScale }, set: onZoomChanged),
               in: 1...6, step: 0.1)
            .accessibilityLabel("Overview and zoom")
            .accessibilityValue(Text(viewportScale, format: .percent.precision(.fractionLength(0))))
    }

    private func preview(size: CGSize) -> some View {
        ZStack {
            Color.black.opacity(0.32)
            if let thumbnail {
                Image(uiImage: thumbnail).resizable().scaledToFit()
                    .accessibilityHidden(true)
            }
            if viewportScale > 1.01 {
                let viewport = TouchViewport(bounds: CGRect(origin: .zero, size: viewBounds),
                                             canvas: canvasSize, zoom: viewportScale, offset: viewportOffset)
                let w = max(1, viewport.frame.width), h = max(1, viewport.frame.height)
                Rectangle().strokeBorder(.white, lineWidth: 2)
                    .background(.white.opacity(0.08))
                    .frame(width: size.width * min(1, viewBounds.width / w),
                           height: size.height * min(1, viewBounds.height / h))
                    .position(x: size.width * (0.5 - viewportOffset.x / w),
                              y: size.height * (0.5 - viewportOffset.y / h))
            }
        }
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { value in
            guard size.width > 0, size.height > 0 else { return }
            onPanNormalized(min(max(value.location.x / size.width, 0), 1),
                            min(max(value.location.y / size.height, 0), 1))
        })
    }

    private func drag(home: CGPoint, size: CGSize) -> some Gesture {
        DragGesture(coordinateSpace: .global)
            .updating($translation) { value, state, _ in state = value.translation }
            .onEnded { value in
                left = home.x + value.predictedEndTranslation.width < size.width / 2
                top = home.y + value.predictedEndTranslation.height < size.height / 2
            }
    }
}
#endif
