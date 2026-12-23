import Foundation

@main
enum ToolbarLayoutTests {
    static let every = ViewerToolbarItem.allCases
    /// Spotlight waits in the editor until someone turns it on.
    static let all = every.filter { $0 != .spotlight }

    static func complete(_ layout: ToolbarLayout) -> Bool {
        let items = layout.shown + layout.hidden
        return items.count == every.count && Set(items) == Set(every)
    }

    static func main() {
        let standard = ToolbarLayout()
        precondition(all.count == 14 && standard.shown == all && standard.hidden == [.spotlight])
        precondition(ToolbarLayout(shown: nil, hidden: nil) == standard)
        for (shown, hidden) in [(["send"], nil), (nil, ["send"]), ("send", ["send"]), ([1, 2], ["send"]), (["send"], 4)] as [(Any?, Any?)] {
            precondition(ToolbarLayout(shown: shown, hidden: hidden) == standard)
        }

        // Duplicates keep the first place. A button missing from both lists
        // came with an update and appears behind its default neighbour.
        var layout = ToolbarLayout(shown: ["launchpad", "send", "launchpad", "pointerMode"], hidden: ["send", "overview", "overview"])
        precondition(complete(layout) && layout.hidden == [.overview, .spotlight])
        precondition(layout.shown.first == .launchpad)
        precondition(layout.shown.firstIndex(of: .shortcuts) == layout.shown.firstIndex(of: .send)! + 1)
        precondition(layout.shown.firstIndex(of: .trackpad) == layout.shown.firstIndex(of: .pointerMode)! + 1)

        // Buttons from a newer build are ignored here, kept in place and saved.
        layout = ToolbarLayout(shown: ["future"] + all.map(\.rawValue) + ["later"], hidden: ["hiddenFuture"])
        precondition(layout.shown == all && layout.hidden == [.spotlight])
        layout.move(from: [0], to: 3)
        layout.setHidden(.launchpad, true)
        precondition(layout.saved.shown.first == "future" && layout.saved.shown.last == "later")
        precondition(layout.saved.hidden == ["hiddenFuture", "spotlight", "launchpad"])
        precondition(ToolbarLayout(shown: layout.saved.shown, hidden: layout.saved.hidden) == layout)

        // The same result as SwiftUI's own move, and nothing on bad offsets.
        layout = standard
        layout.move(from: [all.count - 1], to: 0)
        precondition(layout.shown == [.launchpad] + all.dropLast())
        layout.move(from: [0], to: all.count)
        precondition(layout == standard)
        layout.move(from: [2, 5], to: 0)
        precondition(layout.shown.prefix(3) == [.macKeys, .shortcuts, .pointerMode])
        layout.move(from: [0], to: all.count + 1)
        layout.move(from: [all.count], to: 0)
        precondition(complete(layout) && layout.shown.prefix(3) == [.macKeys, .shortcuts, .pointerMode])

        layout = standard
        for item in all { layout.setHidden(item, true); layout.setHidden(item, true) }
        precondition(layout.shown.isEmpty && layout.hidden == every)
        precondition(layout.visible(monitorDrivesInput: false, keyboardUp: false).isEmpty)
        for item in all.shuffled() { layout.setHidden(item, false) }
        precondition(complete(layout) && layout.hidden == [.spotlight])
        // Turned on, it goes to the end. Hidden again, the toolbar is the default one.
        layout = standard
        layout.setHidden(.spotlight, false)
        precondition(layout.shown == every && layout.hidden.isEmpty && layout != standard)
        precondition(ToolbarLayout(shown: layout.saved.shown, hidden: layout.saved.hidden) == layout)
        layout.setHidden(.spotlight, true)
        precondition(layout == standard)

        // A hidden keyboard button returns while the keyboard needs closing.
        layout = standard
        layout.setHidden(.systemKeyboard, true)
        precondition(!layout.visible(monitorDrivesInput: false, keyboardUp: false).contains(.systemKeyboard))
        precondition(layout.visible(monitorDrivesInput: true, keyboardUp: true).contains(.systemKeyboard))
        // While a monitor takes input the picture's buttons leave the bar only.
        precondition(standard.visible(monitorDrivesInput: true, keyboardUp: false)
                     == [.systemKeyboard, .send, .shortcuts, .narration, .previousSpace, .nextSpace, .missionControl, .launchpad])
        precondition(standard.shown == all)

        // Watching a Mac that couldn't be verified: nothing that needs input, and
        // always the overview, whatever the person hid.
        precondition(standard.visible(monitorDrivesInput: false, keyboardUp: false, watching: true) == [.narration, .overview])
        for bits in 0..<(1 << all.count) {
            var custom = standard
            for (index, item) in all.enumerated() where bits & (1 << index) != 0 { custom.setHidden(item, true) }
            let watching = custom.visible(monitorDrivesInput: false, keyboardUp: bits.isMultiple(of: 2), watching: true)
            precondition(watching.contains(.overview) && Set(watching).isSubset(of: [.narration, .overview]))
            precondition(watching.contains(.narration) == custom.shown.contains(.narration) && watching.count <= 2)
        }

        var random = SystemRandomNumberGenerator()
        layout = ToolbarLayout(shown: ["future"] + all.map(\.rawValue), hidden: [String]())
        for _ in 0..<1000 {
            let item = all.randomElement(using: &random)!
            switch Int.random(in: 0..<3, using: &random) {
            case 0: layout.setHidden(item, true)
            case 1: layout.setHidden(item, false)
            default:
                guard !layout.shown.isEmpty else { continue }
                layout.move(from: [Int.random(in: 0..<layout.shown.count, using: &random)],
                            to: Int.random(in: 0...layout.shown.count, using: &random))
            }
            precondition(complete(layout) && layout.saved.shown.filter { $0 == "future" }.count == 1)
            precondition(ToolbarLayout(shown: layout.saved.shown, hidden: layout.saved.hidden) == layout)
        }
        print("Defaults, damaged data, newer buttons, moves and 1,000 random edits passed")
    }
}
