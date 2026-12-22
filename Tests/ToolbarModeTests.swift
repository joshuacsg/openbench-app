import Foundation

@main
enum ToolbarModeTests {
    static func defaults(_ body: (UserDefaults) -> Void) {
        let suite = "ToolbarModeTests.\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        body(store)
        store.removePersistentDomain(forName: suite)
    }

    /// The Mac rebuilds a temporary display and restarts the stream when the
    /// request changes, so it must be the same under all three toolbars.
    static func moreKeepsDisplayShape() -> Int {
        var checked = 0, pictureChanged = false
        // Safe-area sizes of small to large phones, both ways up, and an iPad.
        for size in [CGSize(width: 320, height: 548), CGSize(width: 375, height: 647), CGSize(width: 390, height: 763),
                     CGSize(width: 430, height: 839), CGSize(width: 667, height: 375), CGSize(width: 750, height: 369),
                     CGSize(width: 1024, height: 1322)] {
            let compact = size.width < 1000
            for collapsed in [false, true] {
                for pad: CGFloat? in [nil, 90, 186, 500] {
                    for keys: CGFloat? in [nil, 165, 244, 420] {
                        // Global top of the docked system keyboard.
                        for keyboardTop: CGFloat? in [nil, size.height - 160, size.height - 300] {
                            func request(_ mode: ToolbarMode, reserve: Bool = true) -> AdaptiveRequest? {
                                let inset = mode.inset(compactWidth: compact, collapsed: collapsed)
                                let room = InputDeckGeometry.available(
                                    CGSize(width: size.width - 16, height: size.height - inset - 8),
                                    keyboardTop: keyboardTop.map { $0 - inset },
                                    reserve: reserve ? mode.reserve(compactWidth: compact, collapsed: collapsed) : 0)
                                let deck = InputDeckGeometry(size: room, padHeight: pad, keysHeight: keys)
                                return AdaptiveRequest(size: deck.video, longEdge: 1280, followsViewport: true)
                            }
                            let full = request(.all)
                            precondition(request(.essential) == full && request(.expanded) == full)
                            // People who already had the full toolbar see no change.
                            precondition(request(.all, reserve: false) == full)
                            if request(.essential, reserve: false) != full { pictureChanged = true }
                            checked += 1
                        }
                    }
                }
            }
        }
        // Without the reserve, these same layouts do ask the Mac for a new display.
        precondition(pictureChanged)
        return checked
    }

    @MainActor static func main() {
        // The key below is the one the saved-host store really writes.
        defaults { store in
            precondition(ToolbarMode.resolve(defaults: store) == .essential)
            precondition(!store.bool(forKey: ToolbarMode.hintKey))
            // The decision holds after this new viewer saves its first Mac.
            SavedHostsStore(defaults: store).add(name: "Studio", host: "192.0.2.1", pixelPort: 9000, penPort: 9001)
            store.set(["trackpad": true], forKey: "viewer.profile.v1.9000.Studio")
            for _ in 0..<3 { precondition(ToolbarMode.resolve(defaults: store) == .essential) }
            precondition(!store.bool(forKey: ToolbarMode.hintKey))
            for mode in ToolbarMode.allCases {
                store.set(mode.rawValue, forKey: ToolbarMode.key)
                for _ in 0..<3 { precondition(ToolbarMode.resolve(defaults: store) == mode) }
            }
        }
        defaults { store in
            SavedHostsStore(defaults: store).add(name: "Studio", host: "192.0.2.1", pixelPort: 9000, penPort: 9001)
            precondition(ToolbarMode.resolve(defaults: store) == .all && store.bool(forKey: ToolbarMode.hintKey))
        }
        defaults { store in
            // Someone who removed their only Mac has still used the app.
            let hosts = SavedHostsStore(defaults: store)
            hosts.add(name: "Studio", host: "192.0.2.1", pixelPort: 9000, penPort: 9001)
            hosts.remove(hosts.hosts[0])
            precondition(hosts.hosts.isEmpty && ToolbarMode.resolve(defaults: store) == .all)
        }
        defaults { store in
            store.set(["trackpad": true], forKey: "viewer.profile.v1.9000.Studio")
            precondition(ToolbarMode.resolve(defaults: store) == .all && store.bool(forKey: ToolbarMode.hintKey))
        }
        for damaged in ["tiny", 7, Data([1])] as [Any] {
            defaults { store in
                store.set(damaged, forKey: ToolbarMode.key)
                precondition(ToolbarMode.resolve(defaults: store) == .all)
            }
        }

        var combinations = 0
        for mode in ToolbarMode.allCases {
            for bits in 0..<8 {
                let sharing = bits & 1 != 0, monitor = bits & 2 != 0, collapsed = bits & 4 != 0
                let parts = ToolbarPart.visible(mode: mode, sharingMedia: sharing, monitorAttached: monitor, collapsed: collapsed)
                precondition(Set(parts).count == parts.count)
                precondition(parts.contains(.mediaStop) == sharing)
                precondition(parts.last == (collapsed ? .show : .close))
                if !collapsed {
                    precondition(parts.contains(.status) && parts.contains(.externalDisplay) == monitor)
                    // Either the full toolbar's own buttons, or the way to them.
                    precondition(parts.contains(.actions) != parts.contains(.more))
                    precondition(parts.contains(.more) == (mode == .essential))
                }
                combinations += 1
            }
        }
        precondition(ToolbarPart.visible(mode: .essential, sharingMedia: false, monitorAttached: false, collapsed: false)
                     == [.status, .keyboard, .send, .more, .close])
        precondition(ToolbarPart.visible(mode: .all, sharingMedia: true, monitorAttached: true, collapsed: false)
                     == [.displays, .streamSettings, .externalDisplay, .status, .mediaStop, .actions, .hide, .close])
        let shapes = moreKeepsDisplayShape()
        print("First use, upgrades, damaged values and \(combinations) toolbar combinations passed")
        print("More and Fewer controls kept the temporary display's shape in \(shapes) layouts")
    }
}
