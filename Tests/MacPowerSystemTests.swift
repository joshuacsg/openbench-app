import Carbon.HIToolbox

/// The parts of the real `MacPowerSystem` that only read: this Mac's clocks and
/// its keyboard layouts. Apart from the fake-only tests, which don't contain it.
@main @MainActor
struct MacPowerSystemTests {
    /// The real clocks, read while this Mac is awake.
    static func clocks() {
        let real = MacPowerSystem()
        let readings = (0..<10_000).map { _ in real.timeAsleep }
        precondition(readings.max()! - readings.min()! < PowerRunner.Limits().asleep, "an awake Mac looks asleep")
    }

    /// The key press, built and inspected but never posted.
    static func shortcut() {
        let events = MacPowerSystem.lockShortcut(key: 12)!
        precondition(events.map(\.type) == [.keyDown, .keyUp])
        precondition(events.allSatisfy {
            $0.getIntegerValueField(.keyboardEventKeycode) == 12
                && $0.flags.contains([.maskCommand, .maskControl])
                && $0.flags.isDisjoint(with: [.maskShift, .maskAlternate])
        })
        precondition(MacPowerSystem.lockShortcut(key: nil) == nil, "a layout without Q pressed something else")

        // Reads every installed layout. Selects none.
        let filter = [kTISPropertyInputSourceType as String: kTISTypeKeyboardLayout as Any] as CFDictionary
        let sources = TISCreateInputSourceList(filter, true)!.takeRetainedValue() as! [TISInputSource]
        let expected: [String: CGKeyCode] = ["US": 12, "German": 12, "French": 0, "Dvorak": 7, "DVORAK-QWERTYCMD": 12]
        var found: [String: CGKeyCode?] = [:]
        for source in sources {
            let value = TISGetInputSourceProperty(source, kTISPropertyInputSourceID)!
            let id = Unmanaged<CFString>.fromOpaque(value).takeUnretainedValue() as String
            let name = String(id.dropFirst("com.apple.keylayout.".count))
            guard expected[name] != nil, let layout = MacPowerSystem.layout(of: source) else { continue }
            found[name] = MacPowerSystem.keyCode(typing: "q", in: layout)
        }
        precondition(found.count == expected.count && expected.allSatisfy { found[$0.key] == $0.value }, "\(found)")
        precondition(MacPowerSystem.currentLayout.flatMap { MacPowerSystem.keyCode(typing: "q", in: $0) } != nil)
    }

    static func main() {
        clocks()
        shortcut()
        print("Clocks while awake and the unposted shortcut passed")
    }
}
