import SwiftUI

/// Everything that floats over the viewer by itself: one column at the top and
/// one stack of messages at the bottom. Neither covers a control below it.
struct ViewerMessages<Top: View>: ViewModifier {
    @ObservedObject var companion: ViewerCompanion
    @ObservedObject var sharingEnd: SharingEnd
    @ObservedObject var clipboardUndo: ViewerClipboardUndo
    let scene: BottomMessage.Scene
    let topInset: CGFloat
    /// Where input goes, for the note about an action that wasn't sent.
    let input: StreamSession
    @ViewBuilder let top: Top
    @Environment(\.narrationFrame) private var narration
    @ScaledMetric(relativeTo: .callout) private var message: CGFloat = 56
    @State private var topFrame = CGRect.zero

    private var shown: [BottomMessage] {
        var wanted = Set<BottomMessage>()
        if sharingEnd.ended || sharingEnd.banner != nil { wanted.insert(.sharingEnd) }
        if companion.notice != nil { wanted.insert(.notice) }
        if clipboardUndo.offer != nil { wanted.insert(.clipboardUndo) }
        if companion.viewOnly { wanted.insert(.viewOnly) }
        return BottomMessage.shown(wanted, in: scene)
    }

    func body(content: Content) -> some View {
        content
            .overlayPreferenceValue(ClearOfMessages.self) { clear in
                GeometryReader { space in
                    let screen = space.frame(in: .global)
                    let area = CGRect(x: screen.minX, y: screen.minY + topInset, width: screen.width,
                                      height: max(0, screen.height - topInset))
                    let head = OverlaySpace.gap(in: area, width: 640, height: message,
                                                clear: scene.held ? clear + [narration] : clear, from: .top)
                    // It has buttons, so it gives way to the hold card only.
                    if let head = head ?? (scene.held ? nil : area) {
                        ViewThatFits(in: .vertical) {
                            top
                            ScrollView { top }
                        }
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { topFrame = $0 }
                        .keepsClear(!scene.held)
                        .frame(width: screen.width, height: head.height, alignment: .top)
                        .offset(y: head.minY - screen.minY)
                    }
                    if let foot = OverlaySpace.gap(in: area, width: 464, height: message + 12,
                                                   clear: clear + [narration, topFrame], from: .bottom) {
                        VStack(spacing: 8) {
                            ViewThatFits(in: .vertical) {
                                ForEach(BottomMessage.fallbacks(shown), id: \.self) { messages in
                                    VStack(spacing: 8) { ForEach(messages, id: \.self) { view(for: $0) } }
                                }
                            }
                            if scene.canAct { StaleInputHint(session: input).id(ObjectIdentifier(input)) }
                        }
                        .frame(width: foot.width, height: foot.height - 12, alignment: .bottom)
                        .offset(x: foot.minX - screen.minX, y: foot.minY - screen.minY)
                    }
                }
            }
            .onChange(of: scene.held, initial: true) { _, held in companion.keepsNotice = held }
            // Here, because a message can move or make room without being new.
            .onChange(of: clipboardUndo.offer) { _, offer in
                guard offer != nil else { return }
                UIAccessibility.post(notification: .announcement, argument: String(localized: "Copied to Mac"))
            }
    }

    @ViewBuilder private func view(for message: BottomMessage) -> some View {
        switch message {
        case .sharingEnd: SharingEndBanner(sharingEnd: sharingEnd)
        case .notice:
            Text(companion.notice ?? "")
                .font(.callout.weight(.medium))
                .padding(12)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                .padding(.horizontal, 12)
                .allowsHitTesting(false)
        case .clipboardUndo: ClipboardUndoBanner(undo: clipboardUndo.undo, dismiss: clipboardUndo.dismiss)
        case .viewOnly: ViewOnlyBanner()
        }
    }
}
