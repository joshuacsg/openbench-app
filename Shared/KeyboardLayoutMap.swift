import Foundation

/// What the Mac's keys type, in its own words. It holds no typed text.
struct MacKeyboardLayout: Codable, Equatable, Sendable {
    static let feature = "keyboard-layout"
    struct Key: Codable, Equatable, Sendable {
        let code: UInt16
        let plain: String
        let shifted: String
        let command: String
        let commandShifted: String
        /// The letter for a control character, so "c" for ^C.
        let control: String

        /// What Shift types, if that is a letter. ß has no single capital.
        var capital: String {
            shifted.count == 1 && shifted.first?.isLetter == true ? shifted
                : plain.uppercased().count == 1 ? plain.uppercased() : plain
        }
    }
    let id: String
    let name: String
    /// An input method such as Korean or Zhuyin reads the key presses.
    let inputMethod: Bool
    /// Empty when macOS can't describe the layout.
    let keys: [Key]
}

/// Lets the key deck and shortcuts follow a paired Mac's layout. The engine
/// takes a key by its US name and the Mac reads that position with its own
/// layout, so a shortcut has to name the position that types its character.
struct KeyboardLayoutMap: Equatable, Sendable {
    typealias Key = MacKeyboardLayout.Key

    let id: String
    let name: String
    /// Keys that type one letter, where they sit on the Mac. Dead keys and
    /// punctuation stay on the symbols page.
    let rows: [[Key]]
    /// The Mac builds its letters from key presses, so text would skip that.
    let composes: Bool
    /// The deck has no number row, where Zhuyin and Kana keep some letters.
    let fitsDeck: Bool
    private let keys: [Key]

    /// nil for anything too broken to follow. The deck then stays QWERTY.
    init?(_ layout: MacKeyboardLayout) {
        var seen = Set<UInt16>()
        let keys = layout.keys.filter { seen.insert($0.code).inserted }
        let name = layout.name.filter { !$0.isNewline }.trimmingCharacters(in: .whitespaces)
        let rows = Self.positions.map { row in
            row.compactMap { code in keys.first { $0.code == code && Self.isLetter($0.plain) } }
        }
        guard layout.keys.count <= 128, !name.isEmpty, keys.filter({ Self.isLetter($0.plain) }).count >= 20,
              rows.allSatisfy({ !$0.isEmpty }) else { return nil }
        (id, self.name, self.rows, self.keys) = (layout.id, String(name.prefix(40)), rows, keys)
        composes = layout.inputMethod && !keys.contains { $0.plain == "a" }
        fitsDeck = !composes || !keys.contains { (18...29).contains($0.code) && Self.isLetter($0.plain) }
    }

    init?(payload: Data) {
        guard let layout = try? JSONDecoder().decode(MacKeyboardLayout.self, from: payload) else { return nil }
        self.init(layout)
    }

    // MARK: Deck

    private static let positions: [[UInt16]] = [
        [12, 13, 14, 15, 17, 16, 32, 34, 31, 35, 33, 30],
        [0, 1, 2, 3, 5, 4, 38, 40, 37, 41, 39],
        [6, 7, 8, 9, 11, 45, 46, 43, 47, 44],
    ]

    private static func isLetter(_ text: String) -> Bool { text.count == 1 && text.first?.isLetter == true }

    // MARK: Shortcuts

    static let control: UInt16 = 2, option: UInt16 = 4, command: UInt16 = 8, shift: UInt16 = 1

    /// The US name of the key that produces `character` on this Mac, or nil
    /// when no key the engine can name does. Space is the same key everywhere.
    func chord(_ character: String, modifiers: UInt16) -> (key: String, modifiers: UInt16)? {
        guard character.count == 1, character != " " else { return (character, modifiers) }
        let shifted = modifiers | Self.shift
        let command = modifiers & Self.command != 0, control = !command && modifiers & Self.control != 0
        // Some layouts type other letters with these held, and those decide there.
        if command {
            if let key = named(character, in: \.command) { return (key, modifiers) }
            if let key = named(character, in: \.commandShifted) { return (key, shifted) }
        } else if control, Self.isLatin(character), let key = named(character, in: \.control) {
            return (key, modifiers)
        }
        let held: [KeyPath<Key, String>] = command ? [\.command, \.commandShifted] : control ? [\.control] : []
        if let key = named(character, in: \.plain, held: held) { return (key, modifiers) }
        if let key = named(character, in: \.shifted, held: held) { return (key, shifted) }
        if control, let key = named(character, in: \.control) { return (key, modifiers) }
        // A Russian Mac has no C, but it has a key that means C with Command.
        if modifiers & (Self.control | Self.option) != 0 || composes {
            if let key = named(character, in: \.command, held: held) { return (key, modifiers) }
            if let key = named(character, in: \.commandShifted, held: held) { return (key, shifted) }
        }
        let lower = character.lowercased()
        return lower == character ? nil : chord(lower, modifiers: shifted)
    }

    /// The key for `text` from a hardware keyboard, where `name` is the key and
    /// Shift is already held or not. nil means it has to go as text.
    func typing(_ name: String, text: String, shift: Bool) -> (key: String, modifiers: UInt16)? {
        let modifiers = shift ? Self.shift : 0
        if name == " " { return (name, modifiers) }
        if composes, let key = named(name.lowercased(), in: \.command) ?? named(name, in: \.plain) {
            return (key, modifiers)
        }
        return named(text, in: shift ? \.shifted : \.plain).map { ($0, modifiers) }
    }

    private static func isLatin(_ text: String) -> Bool { isLetter(text) && text.first?.isASCII == true }

    /// Skips a key that one of the `held` columns turns into another Latin
    /// letter, so Command-: never arrives as Command-Q. A letter that is not
    /// Latin names the key it is printed on, whatever that key then means.
    private func named(_ character: String, in column: KeyPath<Key, String>,
                       held: [KeyPath<Key, String>] = []) -> String? {
        let label = Self.isLetter(character) && !Self.isLatin(character)
        for key in keys where key[keyPath: column] == character {
            let other = !label && held.contains {
                Self.isLatin(key[keyPath: $0]) && key[keyPath: $0].lowercased() != character.lowercased()
            }
            if !other, let name = Self.usNames[key.code] { return name }
        }
        return nil
    }

    /// The characters flux-input maps to a key position without Shift.
    /// Position 10 of ISO keyboards and the extra JIS keys have none.
    static let usNames: [UInt16: String] = [
        0: "a", 1: "s", 2: "d", 3: "f", 4: "h", 5: "g", 6: "z", 7: "x", 8: "c", 9: "v", 11: "b",
        12: "q", 13: "w", 14: "e", 15: "r", 16: "y", 17: "t", 18: "1", 19: "2", 20: "3", 21: "4",
        22: "6", 23: "5", 24: "=", 25: "9", 26: "7", 27: "-", 28: "8", 29: "0", 30: "]", 31: "o",
        32: "u", 33: "[", 34: "i", 35: "p", 37: "l", 38: "j", 39: "'", 40: "k", 41: ";", 42: "\\",
        43: ",", 44: "/", 45: "n", 46: "m", 47: ".", 49: " ", 50: "`",
    ]
}
