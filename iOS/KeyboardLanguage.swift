import Foundation

/// Which enabled iOS keyboard opens first. Public API tells keyboards apart
/// only by language, so two for one language count as one.
enum KeyboardLanguage {
    /// Each language once, in the order iOS lists them.
    static func list(_ modes: [String?]) -> [String] {
        var seen = Set<String>()
        return modes.compactMap { $0 }.filter { isLanguage($0) && seen.insert($0.lowercased()).inserted }
    }

    /// The first keyboard for the saved language. nil rather than a near match,
    /// so the system's own choice stands.
    static func choose(saved: String?, available: [String?]) -> Int? {
        guard let saved, isLanguage(saved) else { return nil }
        return available.firstIndex { $0?.lowercased() == saved.lowercased() }
    }

    private static func isLanguage(_ mode: String) -> Bool { !mode.isEmpty && mode != "emoji" && mode != "dictation" }

    /// Each language in its own words, with the region only to tell two apart.
    static func names(_ languages: [String]) -> [(language: String, name: String)] {
        func short(_ id: String) -> String? {
            let locale = Locale(identifier: id)
            return locale.language.languageCode.flatMap { locale.localizedString(forLanguageCode: $0.identifier) }
        }
        func capitalized(_ name: String, _ id: String) -> String {
            name.prefix(1).uppercased(with: Locale(identifier: id)) + name.dropFirst()
        }
        let shortNames = languages.map(short)
        return languages.enumerated().map { index, id in
            let unique = shortNames.filter { $0 == shortNames[index] }.count == 1
            let name = unique ? shortNames[index] : Locale(identifier: id).localizedString(forIdentifier: id)
            return (id, capitalized(name ?? id, id))
        }
    }
}

#if os(iOS)
import SwiftUI

extension KeyboardLanguage {
    @MainActor static func mode(for saved: String?) -> UITextInputMode? {
        guard saved != nil else { return nil }
        let modes = UITextInputMode.activeInputModes
        return choose(saved: saved, available: modes.map(\.primaryLanguage)).map { modes[$0] }
    }

    @MainActor static var enabled: [String] { list(UITextInputMode.activeInputModes.map(\.primaryLanguage)) }
}

/// Rows for Controls ▸ Keyboard and clipboard.
struct TypingPreferences: View {
    @Binding var profile: ViewerProfile
    @ObservedObject var macLayout: ViewerKeyboardLayout
    @State private var enabled: [String] = []

    var body: some View {
        // Without a report from the Mac this switch would do nothing.
        if macLayout.reported {
            Toggle("Match the Mac’s keyboard layout", isOn: $profile.matchMacLayout)
        }
        Toggle("Correct reviewed text", isOn: $profile.correctDrafts)
        Toggle("Capitalize sentences in reviewed text", isOn: $profile.capitalizeDrafts)
        VStack(alignment: .leading, spacing: 4) {
            Picker("Keyboard language", selection: $profile.keyboardLanguage) {
                Text("Last used").tag(String?.none)
                ForEach(KeyboardLanguage.names(choices), id: \.language) { choice in
                    Text(verbatim: choice.name).tag(String?.some(choice.language))
                }
            }
            if missing {
                Text("Not enabled in iOS Settings").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .onAppear { enabled = KeyboardLanguage.enabled }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            enabled = KeyboardLanguage.enabled
        }
    }

    private var missing: Bool {
        profile.keyboardLanguage != nil && !enabled.isEmpty
            && KeyboardLanguage.choose(saved: profile.keyboardLanguage, available: enabled) == nil
    }

    /// The saved one stays listed, so opening this screen can't lose it.
    private var choices: [String] {
        KeyboardLanguage.list(enabled + [profile.keyboardLanguage])
    }
}

struct TypingPreferencesNote: View {
    @ObservedObject var macLayout: ViewerKeyboardLayout

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Live typing goes to the Mac letter by letter, so iOS can’t correct it. Use Review text for corrections, and for Chinese, Japanese and Korean.")
            if !macLayout.reported {
                Text("Shortcuts assume a US keyboard layout on the Mac. A paired Mac with the current FastPort Host can report its own.")
            }
        }
    }
}
#endif
