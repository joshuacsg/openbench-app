// Runs inside the simulator and carries out one command at a time, so that
// Scripts/simulator-rig.py can walk through the real app. Commands arrive as
// files in RIG_DIR/in and each answer goes to RIG_DIR/out.
import XCTest

final class Driver: XCTestCase {
    private var app = XCUIApplication(bundleIdentifier: "com.joshiee.fastport")
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    private var root = URL(fileURLWithPath: "/")
    private var problems: [String] = []

    /// A failed step is the walk's answer, not the end of the run.
    override func record(_ issue: XCTIssue) { problems.append(issue.compactDescription) }

    /// XCTest waits up to a minute for an app to go idle around every tap, and
    /// an app that shows live video never does. A short pause lets animations
    /// end. This only exists in the test runner.
    private static let capIdleWait: Void = {
        guard let process: AnyClass = NSClassFromString("XCUIApplicationProcess") else { return }
        let pause = { RunLoop.current.run(until: Date().addingTimeInterval(0.4)) }
        let one = NSSelectorFromString("waitForQuiescenceIncludingAnimationsIdle:")
        if let method = class_getInstanceMethod(process, one) {
            let block: @convention(block) (AnyObject, Bool) -> Void = { _, _ in pause() }
            method_setImplementation(method, imp_implementationWithBlock(block))
        }
        let two = NSSelectorFromString("waitForQuiescenceIncludingAnimationsIdle:isPreEvent:")
        if let method = class_getInstanceMethod(process, two) {
            let block: @convention(block) (AnyObject, Bool, Bool) -> Void = { _, _, before in if !before { pause() } }
            method_setImplementation(method, imp_implementationWithBlock(block))
        }
    }()

    func testDrive() throws {
        Self.capIdleWait
        root = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["RIG_DIR"]), isDirectory: true)
        continueAfterFailure = true
        let (inbox, outbox) = (root.appendingPathComponent("in"), root.appendingPathComponent("out"))
        try "ready".write(to: root.appendingPathComponent("ready"), atomically: true, encoding: .utf8)
        var next = 1
        while true {
            let file = inbox.appendingPathComponent("\(next)")
            guard let line = try? String(contentsOf: file, encoding: .utf8) else {
                RunLoop.current.run(until: Date().addingTimeInterval(0.03))
                continue
            }
            problems = []
            let answer = run(line)
            let text = problems.isEmpty ? answer : "FAILED \(problems.joined(separator: "; "))"
            try text.write(to: outbox.appendingPathComponent("\(next)"), atomically: true, encoding: .utf8)
            if line == "quit" { return }
            next += 1
        }
    }

    private func run(_ line: String) -> String {
        let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let (name, value) = (parts[0], parts.count > 1 ? parts[1] : "")
        switch name {
        case "launch":
            app = XCUIApplication(bundleIdentifier: "com.joshiee.fastport")
            app.launchArguments = value.isEmpty ? [] : value.components(separatedBy: "\u{1f}")
            app.launch()
        case "terminate": app.terminate()
        case "on": app = value == "home" ? springboard : XCUIApplication(bundleIdentifier: "com.joshiee.fastport")
        case "activate": app.activate()
        case "home": XCUIDevice.shared.press(.home)
        case "tap": return act(value) { $0.tap() }
        case "hold": return act(value) { $0.press(forDuration: 1.2) }
        case "double": return act(value) { $0.doubleTap() }
        case "at", "holdat":
            let numbers = value.split(separator: " ").compactMap { Double($0) }
            guard numbers.count == 2 else { return "FAILED at needs x y" }
            let point = app.coordinate(withNormalizedOffset: .init(dx: numbers[0], dy: numbers[1]))
            name == "at" ? point.tap() : point.press(forDuration: 1.2)
        case "drag":
            let numbers = value.split(separator: " ").compactMap { Double($0) }
            guard numbers.count == 4 else { return "FAILED drag needs x y x y" }
            app.coordinate(withNormalizedOffset: .init(dx: numbers[0], dy: numbers[1])).press(
                forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: .init(dx: numbers[2], dy: numbers[3])))
        case "type": app.typeText(value)
        case "switch", "try":
            // A row's label doesn't toggle it, only the control at its end.
            // `try` is for one that asks a question first.
            let rows = app.switches.matching(NSPredicate(format: "label == %@", value))
            guard let row = rows.allElementsBoundByIndex.last(where: { $0.isHittable }) else { return "FAILED no switch: \(value)" }
            // A tap on a list that still scrolls only stops it.
            var place = CGRect.null
            for _ in 0..<20 where row.frame != place {
                place = row.frame
                RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            }
            let before = row.value as? String
            let control = row.switches.firstMatch
            if control.exists { control.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.5)).tap() }
            else { row.coordinate(withNormalizedOffset: .init(dx: 1, dy: 0.5)).withOffset(.init(dx: -44, dy: 0)).tap() }
            if name == "try" { return "ok" }
            RunLoop.current.run(until: Date().addingTimeInterval(0.6))
            return rows.allElementsBoundByIndex.last?.value as? String == before ? "FAILED did not change: \(value)" : "ok"
        case "carry":
            // Hold one thing and drop it on another.
            let ends = value.components(separatedBy: " => ")
            guard ends.count == 2, let from = find(ends[0], within: 4), let to = find(ends[1], within: 4) else { return "FAILED carry A => B" }
            from.press(forDuration: 0.8, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.4)
        case "order":
            let ends = value.components(separatedBy: " => ")
            guard ends.count == 2, let first = find(ends[0], within: 4)?.frame, let second = find(ends[1], within: 4)?.frame else { return "FAILED order A => B" }
            guard first.maxY <= second.minY + 8 || first.maxX <= second.minX + 8 else { return "FAILED \(ends[0]) is not before \(ends[1])" }
        case "clear":
            return act(value) { field in
                field.tap()
                let count = (field.value as? String)?.count ?? 0
                field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: count))
            }
        case "see": return find(value, within: 8) == nil ? "FAILED not shown: \(value)" : "ok"
        case "gone":
            let limit = Date().addingTimeInterval(8)
            while Date() < limit {
                // It may go while XCTest looks at it.
                if find(value, within: 0) == nil { problems = []; return "ok" }
                RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            }
            return "FAILED still shown: \(value)"
        case "reach":
            // Until it is well on screen, in whatever scrolls.
            let screen = app.frame.insetBy(dx: 0, dy: 44)
            for turn in 0..<14 {
                if let element = find(value, within: turn == 0 ? 1 : 0), element.isHittable, element.frame.maxY < screen.maxY { problems = []; return "ok" }
                scrollUp()
            }
            return "FAILED never reached: \(value)"
        case "swipe":
            switch value {
            case "up": scroller.swipeUp()
            case "down": scroller.swipeDown()
            case "left": scroller.swipeLeft()
            default: scroller.swipeRight()
            }
        case "alert":
            let button = springboard.buttons[value]
            guard button.waitForExistence(timeout: 8) else { return "FAILED no alert button \(value)" }
            button.tap()
        case "rotate":
            XCUIDevice.shared.orientation = value == "landscape" ? .landscapeLeft : .portrait
        case "shot":
            do { try XCUIScreen.main.screenshot().pngRepresentation.write(to: root.appendingPathComponent("shots/\(value).png")) }
            catch { return "FAILED \(error)" }
        case "value":
            guard let element = find(value, within: 4) else { return "FAILED not shown: \(value)" }
            return String(describing: element.value ?? "")
        case "enabled":
            guard let element = find(value, within: 4) else { return "FAILED not shown: \(value)" }
            return element.isEnabled ? "yes" : "no"
        case "frame":
            guard let element = find(value, within: 4) else { return "FAILED not shown: \(value)" }
            return "\(element.frame)"
        case "tree": return app.debugDescription
        case "alerts": return springboard.alerts.debugDescription
        case "quit": break
        default: return "FAILED unknown command \(name)"
        }
        return "ok"
    }

    /// A swipe would start on the keyboard, which leaves little room on a small phone.
    private func scrollUp() {
        let keyboard = app.keyboards.firstMatch
        guard keyboard.exists, keyboard.frame.minY > 200, keyboard.frame.minY < app.frame.maxY else {
            scroller.swipeUp(velocity: .slow)
            return
        }
        let edge = app.coordinate(withNormalizedOffset: .zero).withOffset(.init(dx: app.frame.midX, dy: keyboard.frame.minY))
        // The bar with suggestions or passwords sits on top of its frame.
        edge.withOffset(.init(dx: 0, dy: -70)).press(forDuration: 0.05, thenDragTo: edge.withOffset(.init(dx: 0, dy: -210)))
    }

    private var scroller: XCUIElement {
        for query in [app.sheets, app.collectionViews, app.scrollViews, app.tables] {
            let shown = query.allElementsBoundByIndex.filter { $0.isHittable }
            if let last = shown.last { return last }
        }
        return app
    }

    /// The label or identifier, whole before part. The last match is the
    /// frontmost one, because a sheet follows what it covers.
    private func find(_ text: String, within limit: TimeInterval) -> XCUIElement? {
        let whole = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@ OR identifier == %@", text, text))
        let part = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@ OR placeholderValue == %@", text, text, text))
        let end = Date().addingTimeInterval(limit)
        repeat {
            for query in [whole, part] {
                let matches = query.allElementsBoundByIndex
                if let hit = matches.last(where: { $0.isHittable }) ?? matches.last { return hit }
            }
            if Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.15)) }
        } while Date() < end
        return nil
    }

    private func act(_ label: String, _ action: (XCUIElement) -> Void) -> String {
        guard find(label, within: 8) != nil else { return "FAILED not shown: \(label)" }
        // It may still be moving into place. A menu ignores taps until it is open.
        var place = CGRect.null
        let limit = Date().addingTimeInterval(20)
        repeat {
            if let element = find(label, within: 0), element.isHittable {
                if element.frame == place {
                    // The screen can change between finding and tapping.
                    problems = []
                    action(element)
                    if problems.isEmpty { return "ok" }
                }
                place = element.frame
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < limit
        return "FAILED covered or off screen: \(label)"
    }
}
