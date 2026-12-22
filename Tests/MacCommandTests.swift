// Standalone, synthetic only. Never initializes MacCommands or calls Accessibility.
// d=$(mktemp -d) && swiftc -parse-as-library Host/MacCommands.swift Tests/MacCommandTests.swift -o "$d/check" && "$d/check"
import Foundation
import ApplicationServices

@main
private enum MacCommandTests {
    static func main() throws {
        focus()
        try menus()
        displays()
        print("Mac command checks passed")
    }

    static func focus() {
        let classify = MacMenuPolicy.textFocus
        precondition(classify(kAXTextFieldRole, nil) == true)
        precondition(classify(kAXTextAreaRole, nil) == true)
        precondition(classify(kAXTextFieldRole, kAXSearchFieldSubrole) == true)
        precondition(classify(kAXStaticTextRole, nil) == false)
        precondition(classify(kAXTextFieldRole, kAXSecureTextFieldSubrole) == nil)
        precondition(classify(kAXGroupRole, kAXSecureTextFieldSubrole) == nil)
        precondition(classify(kAXWindowRole, kAXSystemDialogSubrole) == nil)
        precondition(classify(kAXSheetRole, nil) == nil)
        for id in ["", "com.apple.loginwindow", "com.apple.SecurityAgent",
                   "com.apple.Passwords", "com.apple.systempreferences", "com.apple.CoreAuthUI"] {
            precondition(!MacMenuPolicy.permitsApp(id))
        }
        precondition(MacMenuPolicy.permitsApp("org.example.Editor"))
    }

    final class Node {
        var title: String?
        var enabled = true
        var children: [Node]
        var isMenu: Bool
        var visited = false

        init(_ title: String? = nil, _ children: [Node] = []) {
            self.title = title
            self.children = children
            isMenu = title == nil
        }
    }

    static func menus() throws {
        let zoom = Node("Zoom In")
        let view = Node("View", [Node(nil, [zoom, Node("Private label"), Node("Run Script")])])
        let find = Node("Find Next")
        let submenu = Node(nil, [find])
        let branch = Node("Find", [submenu])
        let edit = Node("Edit", [Node(nil, [branch, Node("Paste"), Node("Delete")])])
        let hidden = [Node("Window"), Node("File"), Node("Services"), Node("Apple")]
        let bar = Node(nil, hidden + [view, edit])
        let tree = MacMenu<Node>(children: { node, limit in
            node.visited = true
            guard node.children.count <= limit else { throw MacCommands.Failure.unavailable }
            return node.children
        }, item: { node, _ in (node.title, node.enabled) }, isMenu: { $0.isMenu })

        let zoomPath = ["View", "Zoom In"]
        let findPath = ["Edit", "Find", "Find Next"]
        let discovered = try tree.resolve(bar)
        precondition(discovered.map(\.path) == [zoomPath, findPath])
        precondition(hidden.allSatisfy { !$0.visited })
        let listing = MacCommandListing(app: 42, bundleID: "org.example.Editor", paths: Set(discovered.map(\.path)))
        precondition(listing.accepts(findPath, bundleID: listing.bundleID, front: 42))
        precondition(!listing.accepts(findPath, bundleID: listing.bundleID, front: 43))
        precondition(!listing.accepts(findPath, bundleID: "org.example.Other", front: 42))
        precondition(!listing.accepts(["View", "Zoom Out"], bundleID: listing.bundleID, front: 42))
        let resolved = try tree.resolve(bar, matching: findPath)
        precondition(resolved.count == 1 && resolved.first?.node === find)
        func reject(_ path: [String]) throws {
            let matches = try tree.resolve(bar, matching: path)
            precondition(matches.isEmpty)
        }
        bar.visited = false
        for invalid in [[], ["View"], ["Edit", "Paste"], ["View", "zoom in"],
                        ["View", "Zoom In\n"], ["View", "Zoom In", "Run"],
                        ["File", "Open Recent", "Something"], ["Edit", "Find", "Find Next", ""],
                        ["View", String(repeating: "x", count: 4096)]] {
            try reject(invalid)
        }
        precondition(!bar.visited)
        for node in [edit, branch, find] {
            node.enabled = false
            try reject(findPath)
            node.enabled = true
        }
        submenu.isMenu = false
        try reject(findPath)
        submenu.isMenu = true
        find.title = "Changed"
        try reject(findPath)
        find.title = "Find Next"
        find.children = [Node()]
        try reject(findPath)
        find.children = []
        let duplicate = Node("Find Next")
        duplicate.enabled = false
        submenu.children.append(duplicate)
        try reject(findPath)
        bar.children.append(Node("View"))
        try reject(zoomPath)
        let oversized = Node(nil, Array(repeating: Node("Other"), count: 65))
        do {
            _ = try tree.resolve(oversized)
            preconditionFailure("Must not accept a partial sibling set")
        } catch MacCommands.Failure.unavailable {}
    }

    static func displays() {
        // A 2880x1800 Retina primary occupies 1440x900 points. The 1x
        // secondary is above and left. The third display is below and right.
        let primary = MacDisplay(id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                                 visible: CGRect(x: 0, y: 40, width: 1440, height: 836), primaryTop: 900)
        let left = MacDisplay(id: 2, frame: CGRect(x: -1920, y: 400, width: 1920, height: 1080),
                              visible: CGRect(x: -1870, y: 400, width: 1870, height: 1056), primaryTop: 900)
        let below = MacDisplay(id: 3, frame: CGRect(x: 200, y: -600, width: 800, height: 600),
                               visible: CGRect(x: 200, y: -600, width: 800, height: 580), primaryTop: 900)
        let screens = [primary, left, below]
        func move(_ window: CGRect, _ id: UInt32? = nil) -> CGPoint? {
            MacDisplay.destination(for: window, displays: screens, requested: id)
        }
        let center = CGRect(x: 420, y: 242, width: 600, height: 400)
        precondition(move(center) == CGPoint(x: -1235, y: -228))
        precondition(move(center, 3) == CGPoint(x: 300, y: 1010))
        precondition(move(center, 1) == center.origin)
        precondition(move(center, 0) == nil && move(center, 9) == nil)
        precondition(move(CGRect(x: 400, y: 1100, width: 600, height: 400)) == CGPoint(x: 840, y: 460))
        precondition(move(CGRect(x: -200, y: 0, width: 600, height: 400)) == CGPoint(x: -1870, y: -556))
        precondition(move(CGRect(x: 0, y: 24, width: 1200, height: 780), 3) == CGPoint(x: 200, y: 920))
        precondition(move(.zero) == nil && move(.null) == nil && move(center.offsetBy(dx: 5000, dy: 0)) == nil)
        precondition(move(CGRect(x: CGFloat.nan, y: 0, width: 100, height: 100)) == nil)
        precondition(MacDisplay.destination(for: center, displays: [primary], requested: nil) == nil)
        precondition(MacDisplay.destination(for: center, displays: [], requested: 1) == nil)
        holding(screens, center)
    }

    static func holding(_ screens: [MacDisplay], _ center: CGRect) {
        func on(_ window: CGRect) -> UInt32? { MacDisplay.holding(window, displays: screens) }
        precondition(on(center) == 1)
        // The 1x display lies above and left of the Retina primary, so its
        // windows have negative origins in the coordinates AX uses.
        precondition(on(CGRect(x: -1500, y: -400, width: 500, height: 300)) == 2)
        precondition(on(CGRect(x: 300, y: 1000, width: 400, height: 200)) == 3)
        // Across the edge at x = 0, y in 0...500 belongs to displays 1 and 2.
        precondition(on(CGRect(x: -600, y: 0, width: 1000, height: 400)) == 2, "Exactly 60%")
        precondition(on(CGRect(x: -590, y: 0, width: 1000, height: 400)) == nil, "59% and 41%")
        precondition(on(CGRect(x: -500, y: 0, width: 1000, height: 400)) == nil, "Half on each")
        precondition(on(CGRect(x: -400, y: 0, width: 1000, height: 400)) == 1)
        // Mostly outside every display, or not a window at all.
        precondition(on(CGRect(x: 1200, y: 300, width: 1000, height: 400)) == nil)
        precondition(on(.zero) == nil && on(.null) == nil && on(.infinite) == nil)
        precondition(on(CGRect(x: CGFloat.nan, y: 0, width: 100, height: 100)) == nil)
        precondition(MacDisplay.holding(center, displays: []) == nil)
        for id in ["com.apple.loginwindow", "com.apple.systempreferences", "com.agilebits.onepassword7",
                   "com.1password.1password", "com.bitwarden.desktop", "com.apple.keychainaccess"] {
            precondition(!MacMenuPolicy.permitsApp(id), "\(id) must not report where its window is")
        }
    }
}
