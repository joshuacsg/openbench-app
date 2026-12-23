import Foundation

@main
enum TypingPreferenceTests {
    static func main() {
        // What UITextInputMode.activeInputModes can hold.
        let modes: [String?] = ["en-US", "emoji", "fr-FR", "fr-FR", nil, "ja-JP", "zh-Hans", "zh-Hant", "dictation", "de-DE"]
        let cases: [(name: String, saved: String?, available: [String?], expected: Int?)] = [
            ("nothing saved", nil, modes, nil),
            ("first keyboard", "en-US", modes, 0),
            ("exact match", "de-DE", modes, 9),
            ("another case", "JA-jp", modes, 5),
            ("two keyboards, one language", "fr-FR", modes, 2),
            ("same language, another region", "en-GB", modes, nil),
            ("language without its region", "de", modes, nil),
            ("same language, another script", "zh-Hant", modes, 7),
            ("removed keyboard", "ko-KR", modes, nil),
            ("emoji", "emoji", modes, nil),
            ("dictation", "dictation", modes, nil),
            ("no keyboards", "en-US", [], nil),
            ("corrupt value", "", ["", nil], nil),
        ]
        for item in cases {
            let found = KeyboardLanguage.choose(saved: item.saved, available: item.available)
            precondition(found == item.expected, item.name)
        }
        precondition(KeyboardLanguage.list(modes) == ["en-US", "fr-FR", "ja-JP", "zh-Hans", "zh-Hant", "de-DE"])
        precondition(KeyboardLanguage.list([nil, "emoji", "dictation", ""]).isEmpty)
        // The saved one stays in the picker once, whether or not it is enabled.
        precondition(KeyboardLanguage.list(["en-US", "ko-KR"] + ["ko-KR"]) == ["en-US", "ko-KR"])

        let names = KeyboardLanguage.names(["de-DE", "ja-JP", "fr-FR", "en-US", "en-GB"]).map(\.name)
        precondition(names[..<3] == ["Deutsch", "日本語", "Français"], "\(names)")
        precondition(Set(names).count == 5 && names[3].hasPrefix("English") && names[4].hasPrefix("English"), "\(names)")
        print("\(cases.count) keyboard choices, the list and its names passed")
    }
}
