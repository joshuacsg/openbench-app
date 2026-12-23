import Foundation

@main
enum ViewerProfileTests {
    static func main() {
        let suite = "ViewerProfileTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        var mac = FluxHost(id: "studio.local:9000", name: "Studio", pixelPort: 9000, penPort: 9001,
                           version: "saved", certSHA256: "", endpoint: .hostPort(host: "studio.local", port: 9000))
        let key = ViewerProfile.key(for: mac)
        let other = FluxHost(id: "travel.local:9000", name: "Travel", pixelPort: 9000, penPort: 9001,
                             version: "saved", certSHA256: "", endpoint: .hostPort(host: "travel.local", port: 9000))
        let otherKey = ViewerProfile.key(for: other)
        precondition(otherKey != key)
        mac.nickname = "My Mac"
        precondition(ViewerProfile.key(for: mac) == key && mac.displayName == "My Mac")

        var value = ViewerProfile.load(key, defaults: defaults)
        precondition(!value.receiveClipboard && !value.autoKeyboard && !value.keyClicks)
        precondition(value.oneHand == OneHandPreferences() && value.oneHand.thumbEdge == .off)
        precondition(!value.oneHand.nudge && !value.oneHand.cancelDrags && !value.oneHand.spotlightTap)
        value.receiveClipboard = true
        value.trackpad = true
        value.trackingSpeed = 1.75
        value.followPointer = false
        value.keyClicks = true
        value.autoKeyboard = true
        value.displaySize = 1120
        value.oneHand.nudge = true
        value.oneHand.cancelDrags = true
        value.oneHand.spotlightTap = true
        for edge in [ThumbEdge.left, .right, .off] {
            value.oneHand.thumbEdge = edge
            value.save(key, defaults: defaults)
            precondition(ViewerProfile.load(key, defaults: defaults) == value)
        }
        value.oneHand.thumbEdge = .right
        value.save(key, defaults: defaults)
        precondition(ViewerProfile.load(key, defaults: defaults) == value)
        precondition(ViewerProfile.load(otherKey, defaults: defaults) == ViewerProfile())
        defaults.set(["trackingSpeed": Double.infinity, "padHeight": -1, "keysHeight": 5000, "displaySize": 4],
                     forKey: otherKey)
        let clamped = ViewerProfile.load(otherKey, defaults: defaults)
        precondition(clamped.trackingSpeed == 1 && clamped.padHeight == 90 && clamped.keysHeight == 420)
        precondition(clamped.displaySize == 1280 && !clamped.receiveClipboard)

        // Each Mac keeps its own toolbar. An older profile has none and keeps
        // its other values, and an untouched one stores nothing.
        precondition(defaults.dictionary(forKey: key)?["toolbarShown"] == nil)
        value.toolbar.setHidden(.launchpad, true)
        value.toolbar.move(from: [0], to: 4)
        value.save(key, defaults: defaults)
        let custom = ViewerProfile.load(key, defaults: defaults)
        precondition(custom == value && custom.toolbar != ToolbarLayout() && custom.trackingSpeed == 1.75)
        precondition(ViewerProfile.load(otherKey, defaults: defaults).toolbar == ToolbarLayout())
        // A profile from an earlier build has no one-handed settings, and a
        // later build may add an edge. Everything else must still load.
        for oneHand: Any? in [nil, "damaged", ["thumbEdge": "top", "nudge": "yes", "later": 1] as [String: Any]] {
            var saved: [String: Any] = ["dedicatedPad": true, "trackingSpeed": 2.5, "dragLock": false]
            saved["oneHand"] = oneHand
            defaults.set(saved, forKey: otherKey)
            let older = ViewerProfile.load(otherKey, defaults: defaults)
            precondition(older.oneHand == OneHandPreferences())
            precondition(older.dedicatedPad && older.trackingSpeed == 2.5 && !older.dragLock)
        }
        ViewerProfile().save(key, defaults: defaults)
        precondition(!ViewerProfile.load(key, defaults: defaults).receiveClipboard)
        precondition(ViewerProfile.load(key, defaults: defaults) == ViewerProfile())
        checkDisplayOptions(key, defaults)
        checkTypingOptions(key, defaults)
        print("Per-Mac settings, opt-ins, nickname changes, clamping and reset passed")
    }

    /// Saved before these options existed: nothing may start or resize itself.
    static func checkDisplayOptions(_ key: String, _ defaults: UserDefaults) {
        defaults.set(["displaySize": 1440, "followViewport": true, "trackpad": true], forKey: key)
        var value = ViewerProfile.load(key, defaults: defaults)
        precondition(value.displaySize == 1440 && value.trackpad)
        precondition(!value.autoResize && !value.resizesItself && !value.startAdaptive && value.pointToDialogs)
        value.autoResize = true
        value.startAdaptive = true
        value.pointToDialogs = false
        value.save(key, defaults: defaults)
        precondition(ViewerProfile.load(key, defaults: defaults) == value && value.resizesItself)
        value.followViewport = false
        precondition(!value.resizesItself, "A fixed shape has nothing to match")
        defaults.set(["autoResize": "yes", "startAdaptive": 3.5, "pointToDialogs": []], forKey: key)
        let broken = ViewerProfile.load(key, defaults: defaults)
        precondition(!broken.autoResize && !broken.startAdaptive && broken.pointToDialogs)
        ViewerProfile().save(key, defaults: defaults)
        precondition(ViewerProfile.load(key, defaults: defaults) == ViewerProfile())
    }

    /// Saved before these options existed: drafts stay as typed.
    static func checkTypingOptions(_ key: String, _ defaults: UserDefaults) {
        defaults.set(["keyClicks": true, "trackingSpeed": 1.5], forKey: key)
        var value = ViewerProfile.load(key, defaults: defaults)
        precondition(value.keyClicks && value.trackingSpeed == 1.5)
        precondition(!value.correctDrafts && !value.capitalizeDrafts && value.keyboardLanguage == nil && value.matchMacLayout)
        value.save(key, defaults: defaults)
        precondition(defaults.dictionary(forKey: key)?["keyboardLanguage"] == nil)
        value.correctDrafts = true
        value.capitalizeDrafts = true
        value.keyboardLanguage = "de-DE"
        value.matchMacLayout = false
        value.save(key, defaults: defaults)
        precondition(ViewerProfile.load(key, defaults: defaults) == value)
        for broken in ["", String(repeating: "x", count: 41), 7, ["de"], Data()] as [Any] {
            defaults.set(["keyClicks": true, "correctDrafts": "yes", "capitalizeDrafts": [1], "matchMacLayout": "no",
                          "keyboardLanguage": broken], forKey: key)
            var expected = ViewerProfile()
            expected.keyClicks = true
            precondition(ViewerProfile.load(key, defaults: defaults) == expected, "\(broken)")
        }
        ViewerProfile().save(key, defaults: defaults)
        precondition(ViewerProfile.load(key, defaults: defaults) == ViewerProfile())
    }
}
