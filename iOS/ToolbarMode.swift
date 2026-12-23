import Foundation

/// How much of the stream toolbar to show, for every Mac.
enum ToolbarMode: String, CaseIterable {
    /// Status, Keyboard, Send, More and Close. The first-use default.
    case essential
    /// The full toolbar after More. It offers the way back.
    case expanded
    /// The full toolbar as people who already used the app know it.
    case all

    static let key = "viewer.toolbarMode.v1"
    static let hintKey = "viewer.firstHintShown.v1"

    /// Decide once, at launch, before this launch can save a Mac. A removed Mac
    /// leaves an empty list behind, which still means the app was used before.
    @discardableResult
    static func resolve(defaults: UserDefaults = .standard) -> Self {
        if let stored = defaults.object(forKey: key) {
            return (stored as? String).flatMap(Self.init) ?? .all
        }
        let used = defaults.object(forKey: "savedHosts.v1") != nil ||
            defaults.dictionaryRepresentation().keys.contains { $0.hasPrefix("viewer.profile.v1.") }
        let mode: Self = used ? .all : .essential
        defaults.set(mode.rawValue, forKey: key)
        if used { defaults.set(true, forKey: hintKey) }
        return mode
    }

    /// Room above the picture. On a compact width the full toolbar has two rows.
    func inset(compactWidth: Bool, collapsed: Bool) -> CGFloat {
        collapsed ? 0 : (compactWidth && self != .essential ? 104 : 58)
    }

    /// What More would take from the picture. A temporary Mac display leaves this
    /// out of its shape, because a new shape rebuilds it and restarts the stream.
    func reserve(compactWidth: Bool, collapsed: Bool) -> CGFloat {
        Self.all.inset(compactWidth: compactWidth, collapsed: collapsed) -
            inset(compactWidth: compactWidth, collapsed: collapsed)
    }
}

/// Everything the stream toolbar can hold, leading to trailing.
enum ToolbarPart: Hashable {
    case displays, streamSettings, externalDisplay, status, mediaStop
    case keyboard, send, more
    /// The person's own buttons, led by Controls. See `ToolbarLayout`.
    case actions
    case hide, show, close

    static func visible(mode: ToolbarMode, sharingMedia: Bool, monitorAttached: Bool, collapsed: Bool) -> [Self] {
        let stop: [Self] = sharingMedia ? [.mediaStop] : []
        if collapsed { return stop + [.show] }
        let monitor: [Self] = monitorAttached ? [.externalDisplay] : []
        if mode == .essential { return monitor + [.status] + stop + [.keyboard, .send, .more, .close] }
        return [.displays, .streamSettings] + monitor + [.status] + stop + [.actions, .hide, .close]
    }

    /// Goes with any text that sends people to this part, when the short toolbar
    /// that new viewers start with leaves it out.
    var direction: String? {
        let short = Self.visible(mode: .essential, sharingMedia: true, monitorAttached: true, collapsed: false)
        return short.contains(self) ? nil : String(localized: "With the short toolbar, tap More (…) first.")
    }
}

#if os(iOS)
import SwiftUI

/// One card for a new viewer. It stays until Got it or the first click that
/// reaches the Mac, and only its own area takes touches.
struct FirstStreamHint: View {
    let input: InputManager
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Tap to click. Tap with two fingers to right-click. To zoom, open More, then Overview.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Button("Got it", action: dismiss)
                .buttonStyle(.borderedProminent)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(14)
        .frame(maxWidth: 420)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .keepsTouches()
        .environment(\.colorScheme, .dark)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .accessibilityElement(children: .contain)
        .keepsClear()
        .onAppear { input.onPress = dismiss }
        .onDisappear { input.onPress = nil }
    }
}
#endif
