import Carbon
import Foundation

/// Reads the layouts macOS ships without selecting one, and posts no event.
@main
@MainActor
enum KeyboardLayoutTests {
    static func data(_ source: TISInputSource) -> Data {
        let value = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)!
        return Unmanaged<CFData>.fromOpaque(value).takeUnretainedValue() as Data
    }

    static func source(_ name: String) -> TISInputSource {
        let filter = [kTISPropertyInputSourceID as String: "com.apple.keylayout." + name] as CFDictionary
        let found = TISCreateInputSourceList(filter, true).takeRetainedValue() as! [TISInputSource]
        precondition(found.count == 1, "macOS has no \(name) layout")
        return found[0]
    }

    /// What the Mac types for a key name, using the engine's US positions.
    static func types(_ sent: InputManager.SentKey, on layout: Data) -> String {
        guard let code = KeyboardLayoutMap.usNames.first(where: { $0.value == sent.key })?.key else { return "" }
        var bits = 0
        if sent.modifiers & 1 != 0 { bits |= shiftKey }
        if sent.modifiers & 8 != 0 { bits |= cmdKey }
        return KeyboardLayoutSource.character(code, modifiers: bits, layout: layout)
    }

    static let alphabet = "abcdefghijklmnopqrstuvwxyz".map(String.init)

    static func rows(_ map: KeyboardLayoutMap) -> [String] { map.rows.map { $0.map(\.plain).joined() } }

    static func shippedLayouts() {
        for name in ["US", "ABC", "French", "French-PC", "German", "Spanish", "Spanish-ISO", "Dvorak",
                     "DVORAK-QWERTYCMD", "Russian", "KANA"] {
            let source = source(name), data = data(source)
            let map = KeyboardLayoutMap(KeyboardLayoutSource.layout(of: source))!
            for letter in alphabet {
                let sent = map.chord(letter, modifiers: 8)
                precondition(sent.map { types($0, on: data) } == letter, "\(name) Command-\(letter)")
            }
            // Every key on the deck types its own label, with and without Shift.
            for key in map.rows.joined() {
                precondition(types(map.chord(key.plain, modifiers: 0)!, on: data) == key.plain, "\(name) \(key.plain)")
                guard key.shifted.count == 1 else { continue }
                precondition(types(map.chord(key.shifted, modifiers: 0)!, on: data) == key.shifted, "\(name) \(key.shifted)")
            }
            print("\(name) (\(map.name)): 26 of 26 Command shortcuts, rows \(rows(map).joined(separator: " / "))")
        }
    }

    /// Every layout macOS ships: a Command shortcut lands on its letter, or on
    /// nothing when the layout has no such key. Never on another letter.
    static func everyLayout() {
        let all = TISCreateInputSourceList(nil, true).takeRetainedValue() as! [TISInputSource]
        var followed = 0, qwerty = 0, refused = 0
        for source in all where TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) != nil {
            let layout = KeyboardLayoutSource.layout(of: source)
            guard let map = KeyboardLayoutMap(layout) else { qwerty += 1; continue }
            followed += 1
            let data = data(source)
            for letter in alphabet {
                guard let sent = map.chord(letter, modifiers: 8) else { refused += 1; continue }
                precondition(types(sent, on: data) == letter, "\(layout.id) Command-\(letter)")
            }
        }
        precondition(followed > 100)
        print("All \(followed + qwerty) shipped layouts: \(followed) followed, \(qwerty) stay on QWERTY, "
              + "\(refused) of \(followed * 26) Command letters refused, 0 wrong")
    }

    static func deckAndShortcuts() {
        let french = KeyboardLayoutMap(KeyboardLayoutSource.layout(of: source("French")))!
        precondition(rows(french) == ["azertyuiop", "qsdfghjklmù", "wxcvbn"])
        precondition(french.chord("a", modifiers: 8)! == ("q", 8) && french.chord("q", modifiers: 8)! == ("a", 8))
        precondition(french.chord("1", modifiers: 8)! == ("1", 9), "Digits need Shift there")
        precondition(french.chord("A", modifiers: 8)! == ("q", 9))
        precondition(french.chord("[", modifiers: 8) == nil, "Only Option types it, so no key name does")
        precondition(french.chord("@", modifiers: 8) == nil, "Key 10 has no US name")
        precondition(french.chord("Tab", modifiers: 8)! == ("Tab", 8))
        let german = KeyboardLayoutMap(KeyboardLayoutSource.layout(of: source("German")))!
        precondition(rows(german) == ["qwertzuiopü", "asdfghjklöä", "yxcvbnm"])
        precondition(german.chord("z", modifiers: 8)! == ("y", 8) && german.chord("ü", modifiers: 8)! == ("[", 8))
        let russian = KeyboardLayoutMap(KeyboardLayoutSource.layout(of: source("Russian")))!
        precondition(russian.chord("ф", modifiers: 8)! == ("a", 8), "The key with that label")
        precondition(russian.rows[0].count == 12)
    }

    /// On a US Mac nothing may change. The engine adds Shift for a shifted name.
    static func sameOnUS() {
        let us = KeyboardLayoutMap(KeyboardLayoutSource.layout(of: source("US")))!
        precondition(rows(us) == ["qwertyuiop", "asdfghjkl", "zxcvbnm"])
        let data = data(source("US"))
        var checked = 0
        for value in UInt8(32)...126 {
            let character = String(UnicodeScalar(value))
            for modifiers in UInt16(1)...15 where modifiers & 14 != 0 {
                let sent = us.chord(character, modifiers: modifiers)!
                let direct = KeyboardLayoutMap.usNames.first { $0.value == character }
                if direct != nil { precondition(sent == (character, modifiers)) }
                else { precondition(sent.modifiers == modifiers | 1 && types((sent.key, 1), on: data) == character) }
                checked += 1
            }
        }
        precondition(checked == 95 * 14)
    }

    static func payloads() throws {
        let layout = KeyboardLayoutSource.layout(of: source("German"))
        let payload = try JSONEncoder().encode(layout)
        precondition(payload.count < 8 * 1024 && KeyboardLayoutMap(payload: payload) == KeyboardLayoutMap(layout))
        let few = MacKeyboardLayout(id: "x", name: "Few", keys: Array(layout.keys.prefix(19)))
        let unnamed = MacKeyboardLayout(id: "x", name: " \n", keys: layout.keys)
        let flood = MacKeyboardLayout(id: "x", name: "Flood", keys: (0..<129).map {
            .init(code: $0, plain: "a", shifted: "A", command: "a") })
        let repeated = MacKeyboardLayout(id: "x", name: "Repeated", keys: (0..<40).map { _ in
            .init(code: 0, plain: "a", shifted: "A", command: "a") })
        for broken in [few, unnamed, flood, repeated, MacKeyboardLayout(id: "", name: "", keys: [])] {
            precondition(KeyboardLayoutMap(broken) == nil, broken.name)
        }
        for text in ["", "{}", "[]", "{\"id\":\"a\",\"name\":\"b\",\"keys\":[{\"code\":-1}]}"] {
            precondition(KeyboardLayoutMap(payload: Data(text.utf8)) == nil)
        }
    }

    // MARK: The viewer's side

    static var wire: [String] = []

    static func input() -> InputManager {
        wire = []
        let input = InputManager()
        input.sendControl = {
            switch $0 {
            case .keyEvent(let key, let modifiers, let pressed): wire.append("\(pressed ? "+" : "-")\(key)/\(modifiers)")
            case .textInput(let text): wire.append("text \(text)")
            default: preconditionFailure("Unexpected message")
            }
        }
        return input
    }

    static func payload(_ name: String) throws -> Data {
        try JSONEncoder().encode(KeyboardLayoutSource.layout(of: source(name)))
    }

    static func viewer() throws {
        let input = input()
        let follower = ViewerKeyboardLayout()
        var refused = 0
        follower.drive(input) { refused += 1 }

        func press(_ key: String, _ modifiers: UInt16, typed: String? = nil) {
            input.keyDown(key, modifiers: modifiers, typed: typed)
            input.keyUp(key, modifiers: modifiers)
            input.cancelPendingControls()
        }
        // Unpaired, older host, malformed and switched off: as it always was.
        func untouched() {
            wire = []
            press("a", 8); press("[", 8); press("é", 0, typed: "é"); press("2", 1, typed: "@"); press("Tab", 8)
            precondition(wire == ["+a/8", "-a/8", "+[/8", "-[/8", "+é/0", "-é/0", "+2/1", "-2/1", "+Tab/8", "-Tab/8"])
            precondition(refused == 0 && input.keysDown.isEmpty)
        }
        untouched()
        follower.receive(Data("{}".utf8))
        precondition(follower.reported && follower.active == nil)
        untouched()
        follower.receive(try payload("French"))
        follower.enabled = false
        untouched()
        follower.enabled = true
        precondition(follower.active?.name == "French" || follower.active?.id.hasSuffix(".French") == true)

        wire = []
        press("a", 8); press("Tab", 8)
        precondition(wire == ["+q/8", "-q/8", "+Tab/8", "-Tab/8"])
        wire = []
        press("[", 8)
        precondition(wire.isEmpty && refused == 1 && !input.canSend("[", modifiers: 8) && input.canSend("a", modifiers: 8))

        // A hardware key types what it says, as a key where the Mac has one.
        wire = []
        press("a", 0, typed: "a"); press("a", 1, typed: "A"); press("é", 0, typed: "é")
        press("7", 1, typed: "&"); press("2", 1, typed: "@"); press("1", 0, typed: "1"); press("Escape", 0, typed: "\u{1B}")
        precondition(wire == ["+q/0", "-q/0", "+q/1", "-q/1", "+2/0", "-2/0", "text &", "text @", "text 1",
                              "+Escape/0", "-Escape/0"], "\(wire)")

        // A layout change between down and up releases the key that went down.
        wire = []
        input.keyDown("a", modifiers: 8)
        precondition(input.keysDown == ["q": 8], "The lease and releases use the Mac's key")
        follower.receive(try payload("German"))
        input.keyUp("a", modifiers: 8)
        input.keyDown("z", modifiers: 8)
        follower.receive(try payload("French"))
        input.releaseHeld()
        precondition(wire == ["+q/8", "-q/8", "+y/8", "-y/8"] && input.keysDown.isEmpty)
        input.cancelPendingControls()

        // A lost link keeps the layout. Closing the stream forgets it.
        follower.receive(nil)
        precondition(follower.active != nil && follower.reported)
        follower.receive(try JSONEncoder().encode(MacKeyboardLayout(id: "odd", name: "Odd", keys: [])))
        precondition(follower.active == nil)
        untouchedAfter(input)
        follower.receive(try payload("French"))
        follower.ended()
        precondition(follower.active == nil && !follower.reported)
        untouchedAfter(input)
    }

    static func untouchedAfter(_ input: InputManager) {
        wire = []
        input.keyDown("a", modifiers: 8)
        input.keyUp("a", modifiers: 8)
        input.cancelPendingControls()
        precondition(wire == ["+a/8", "-a/8"])
    }

    // MARK: The Mac's side

    static func reporting() {
        final class Bench { var name = "US"; var changed: (@MainActor () -> Void)?; var stops = 0; var sent: [String] = [] }
        let mac = Bench()
        let feature = KeyboardLayoutSource(read: { KeyboardLayoutSource.layout(of: source(mac.name)) },
                                           observe: { mac.changed = $0; return { mac.stops += 1; mac.changed = nil } })
        precondition(KeyboardLayoutSource.worksInViewOnly && KeyboardLayoutSource.name == "keyboard-layout")
        feature.attach { mac.sent.append($0.id) }
        mac.changed?()
        precondition(mac.sent == ["com.apple.keylayout.US"], "Only a change is news")
        mac.name = "French"
        mac.changed?()
        feature.receive(Data("{\"select\":\"German\"}".utf8))
        precondition(mac.sent == ["com.apple.keylayout.US", "com.apple.keylayout.French"])
        let late = mac.changed
        feature.detached()
        late?()
        precondition(mac.stops == 1 && mac.changed == nil && mac.sent.count == 2)
        feature.attach { mac.sent.append($0.id) }
        precondition(mac.sent.count == 3, "A new attachment always gets the layout")
        feature.detached()

        let before = KeyboardLayoutSource.current()
        precondition(KeyboardLayoutMap(before) != nil, "This Mac's own layout is readable")
        precondition(KeyboardLayoutSource.current() == before)
    }

    static func main() throws {
        shippedLayouts()
        everyLayout()
        deckAndShortcuts()
        sameOnUS()
        try payloads()
        try viewer()
        reporting()
        print("Layouts, shortcuts, hardware typing, malformed reports and releases passed")
    }
}
