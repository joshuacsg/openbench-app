import Foundation

/// The one or two languages of a reviewed draft.
struct DictationLanguages: Equatable {
    let first: String
    /// nil when there is none, or when it is the first one again.
    let other: String?

    init(first: String, second: String) {
        self.first = first
        other = second.isEmpty || Self.same(first, second) ? nil : second
    }

    /// The system writes one language as en_US and as en-US.
    static func same(_ a: String, _ b: String) -> Bool {
        Locale(identifier: a).identifier(.bcp47) == Locale(identifier: b).identifier(.bcp47)
    }

    /// Dictating again in the same draft goes on in the language used last.
    func resuming(_ last: String) -> String { last == other ? last : first }

    static func fullName(_ id: String) -> String { Locale.current.localizedString(forIdentifier: id) ?? id }

    /// Without the region, unless both are the same language.
    func name(_ id: String) -> String {
        let codes = [first, other ?? ""].map { Locale(identifier: $0).language.languageCode?.identifier }
        guard codes[0] != codes[1], let code = Locale(identifier: id).language.languageCode?.identifier,
              let name = Locale.current.localizedString(forLanguageCode: code) else { return Self.fullName(id) }
        return name
    }
}

#if os(iOS)
import Speech
import SwiftUI

/// Review text redraws several times a second. Equatable, because rebuilding an
/// open menu loses the tap on its item.
struct DictationLanguageMenu: View, Equatable {
    @Binding var first: String
    @Binding var second: String
    let stacked: Bool

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.first == rhs.first && lhs.second == rhs.second && lhs.stacked == rhs.stacked
    }

    private static let supported = SFSpeechRecognizer.supportedLocales().map(\.identifier).sorted {
        DictationLanguages.fullName($0).localizedCaseInsensitiveCompare(DictationLanguages.fullName($1)) == .orderedAscending
    }
    private static let spellings = Dictionary(supported.map { (Locale(identifier: $0).identifier(.bcp47), $0) },
                                              uniquingKeysWith: { first, _ in first })

    var body: some View {
        Menu {
            Picker("First language", selection: listed($first)) { choices }.pickerStyle(.menu)
            Picker("Second language", selection: listed($second)) {
                Text("None").tag("")
                choices
            }
            .pickerStyle(.menu)
        } label: {
            Label(title, systemImage: "globe").lineLimit(stacked ? nil : 1)
        }
    }

    private var title: String {
        let languages = DictationLanguages(first: first, second: second)
        guard let other = languages.other else { return DictationLanguages.fullName(first) }
        return languages.name(first) + " | " + languages.name(other)
    }

    private var choices: some View {
        ForEach(Self.supported, id: \.self) { Text(verbatim: DictationLanguages.fullName($0)).tag($0) }
    }

    /// The same language can be stored in another spelling than the list uses.
    private func listed(_ value: Binding<String>) -> Binding<String> {
        Binding {
            Self.spellings[Locale(identifier: value.wrappedValue).identifier(.bcp47)] ?? value.wrappedValue
        } set: { value.wrappedValue = $0 }
    }
}

/// Two buttons instead of a segmented control, which ignores large text sizes.
struct DictationLanguageSwitch: View {
    @ObservedObject var voice: ReviewDictation
    let languages: DictationLanguages
    let stacked: Bool

    var body: some View {
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 6))
        layout {
            ForEach([languages.first, languages.other].compactMap { $0 }, id: \.self) { id in
                let active = voice.locale == id
                Button { voice.switchLanguage(to: id) } label: {
                    Text(verbatim: languages.name(id)).lineLimit(stacked ? nil : 1)
                }
                .buttonStyle(.bordered)
                .tint(active ? .accentColor : .secondary)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .disabled(!voice.hearing)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Dictation language")
    }
}

struct DictationIndicator: View {
    @ObservedObject var voice: ReviewDictation
    let languages: DictationLanguages

    var body: some View {
        Group {
            if voice.switching {
                Text("Switching…")
            } else if voice.hearing {
                Label("Listening in \(languages.name(voice.locale))", systemImage: "waveform")
            } else if let other = languages.other, voice.unavailable.contains(other) {
                Text("\(languages.name(other)): not available on this device")
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
    }
}
#endif
