import Foundation

/// A button people can move or hide. Case order is the default order. Raw
/// values are saved, so never rename one.
enum ViewerToolbarItem: String, CaseIterable {
    case pointerMode, trackpad, macKeys, systemKeyboard, send, shortcuts
    case adjustSelection, nearbyControls, narration
    case overview, previousSpace, nextSpace, missionControl, launchpad
    case spotlight

    /// These act on the picture, which is hidden while a monitor takes input.
    fileprivate var needsPicture: Bool {
        [.pointerMode, .trackpad, .macKeys, .adjustSelection, .nearbyControls, .overview].contains(self)
    }

    /// No use while the Mac's owner blocks input.
    var actsOnMac: Bool { ![.pointerMode, .overview, .narration].contains(self) }

    /// Offered in the editor, and only there until someone turns it on.
    fileprivate var startsHidden: Bool { self == .spotlight }

    fileprivate var position: Int { Self.allCases.firstIndex(of: self)! }
}

/// The order and visibility of the toolbar buttons for one Mac.
struct ToolbarLayout: Equatable {
    // Raw names, so a button saved by a newer build survives a visit to this one.
    private var shownNames = ViewerToolbarItem.allCases.filter { !$0.startsHidden }.map(\.rawValue)
    private var hiddenNames = ViewerToolbarItem.allCases.filter(\.startsHidden).map(\.rawValue)

    init() {}

    /// Both lists are needed to tell a hidden button from one added by an update.
    init(shown: Any?, hidden: Any?) {
        guard let shown = shown as? [String], let hidden = hidden as? [String] else { return }
        var seen = Set<String>()
        shownNames = shown.filter { seen.insert($0).inserted }
        hiddenNames = hidden.filter { seen.insert($0).inserted }
        for item in ViewerToolbarItem.allCases where !seen.contains(item.rawValue) {
            if item.startsHidden { hiddenNames.append(item.rawValue) } else { insert(item) }
        }
    }

    var saved: (shown: [String], hidden: [String]) { (shownNames, hiddenNames) }

    var shown: [ViewerToolbarItem] { shownNames.compactMap(ViewerToolbarItem.init) }
    var hidden: [ViewerToolbarItem] {
        hiddenNames.compactMap(ViewerToolbarItem.init).sorted { $0.position < $1.position }
    }

    /// What the bar holds right now. The keyboard's button returns while the
    /// keyboard is up, because a focused Mac text field can open it by itself.
    /// `watching` is a Mac that couldn't be verified: nothing that needs input,
    /// but always the overview, which is then the only way to zoom.
    func visible(monitorDrivesInput: Bool, keyboardUp: Bool, watching: Bool = false) -> [ViewerToolbarItem] {
        var items = shown
        if watching {
            items.removeAll { $0.actsOnMac || $0 == .pointerMode }
            if !items.contains(.overview) { items.append(.overview) }
            return items.filter { !monitorDrivesInput || !$0.needsPicture }
        }
        if keyboardUp && !items.contains(.systemKeyboard) { items.append(.systemKeyboard) }
        return items.filter { !monitorDrivesInput || !$0.needsPicture }
    }

    mutating func setHidden(_ item: ViewerToolbarItem, _ hide: Bool) {
        guard shownNames.contains(item.rawValue) == hide else { return }
        if hide {
            shownNames.removeAll { $0 == item.rawValue }
            hiddenNames.append(item.rawValue)
        } else {
            hiddenNames.removeAll { $0 == item.rawValue }
            insert(item)
        }
    }

    /// Offsets are positions in `shown`, as `onMove` reports them.
    mutating func move(from source: IndexSet, to destination: Int) {
        var items = shown
        guard source.allSatisfy(items.indices.contains), (0...items.count).contains(destination) else { return }
        let moving = source.map { items[$0] }
        let target = destination - source.count { $0 < destination }
        items.removeAll { moving.contains($0) }
        items.insert(contentsOf: moving, at: target)
        // Unknown names keep their slots.
        var next = items.makeIterator()
        shownNames = shownNames.map { ViewerToolbarItem(rawValue: $0) == nil ? $0 : next.next()!.rawValue }
    }

    /// Behind the closest button that precedes it by default.
    private mutating func insert(_ item: ViewerToolbarItem) {
        let earlier = Set(ViewerToolbarItem.allCases.prefix(item.position))
        let neighbour = shown.filter(earlier.contains).max { $0.position < $1.position }
        let index = neighbour.flatMap { shownNames.firstIndex(of: $0.rawValue) }.map { $0 + 1 }
        shownNames.insert(item.rawValue, at: index ?? 0)
    }
}
