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
        value.receiveClipboard = true
        value.trackpad = true
        value.trackingSpeed = 1.75
        value.followPointer = false
        value.keyClicks = true
        value.autoKeyboard = true
        value.displaySize = 1120
        value.save(key, defaults: defaults)
        precondition(ViewerProfile.load(key, defaults: defaults) == value)
        precondition(ViewerProfile.load(otherKey, defaults: defaults) == ViewerProfile())
        defaults.set(["trackingSpeed": Double.infinity, "padHeight": -1, "keysHeight": 5000, "displaySize": 4],
                     forKey: otherKey)
        let clamped = ViewerProfile.load(otherKey, defaults: defaults)
        precondition(clamped.trackingSpeed == 1 && clamped.padHeight == 90 && clamped.keysHeight == 420)
        precondition(clamped.displaySize == 1280 && !clamped.receiveClipboard)
        ViewerProfile().save(key, defaults: defaults)
        precondition(!ViewerProfile.load(key, defaults: defaults).receiveClipboard)
        print("Per-Mac settings, opt-ins, nickname changes, clamping and reset passed")
    }
}
