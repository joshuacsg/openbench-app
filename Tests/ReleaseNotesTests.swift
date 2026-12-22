import Foundation

@main
enum ReleaseNotesTests {
    /// Fixed help text that names Controls says how to reach it, and every
    /// language names More as its button does.
    static func checkCatalog() {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../Localizations/Localizable.xcstrings")
        let root = try! JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        let strings = root["strings"] as! [String: [String: Any]]
        func values(_ key: String) -> [String: String] {
            (strings[key]!["localizations"] as! [String: [String: [String: String]]]).mapValues { $0["stringUnit"]!["value"]! }
        }
        let more = values("More")
        let help = strings.keys.filter { $0.contains("open Controls") } + [ToolbarPart.actions.direction!]
        precondition(help.count >= 2)
        for key in help {
            for (language, text) in values(key) {
                precondition(text.contains(more[language]!) && text.contains("(…)"), "\(language): \(key)")
            }
        }
    }

    static func main() {
        let all = ReleaseNotes.all
        let notes = all.flatMap(\.notes)
        precondition((1...6).contains(all.count) && notes.count >= 8)
        precondition(Set(all.map(\.id)).count == all.count)
        precondition(all.map { $0.year * 12 + $0.month } == all.map { $0.year * 12 + $0.month }.sorted(by: >))
        for release in all {
            precondition(!release.notes.isEmpty && release.title.contains(release.id) && release.title.contains("\(release.year)"))
            precondition(Set(release.notes.map(\.id)).count == release.notes.count)
        }
        for note in notes {
            precondition(!note.title.isEmpty && note.title.count <= 60, note.title)
            precondition(!note.detail.isEmpty && note.detail.count <= 160, note.detail)
        }
        // A new viewer's toolbar lacks most buttons. Directions must reach them anyway.
        let short = ToolbarPart.visible(mode: .essential, sharingMedia: false, monitorAttached: true, collapsed: false)
        for note in notes {
            if note.detail.contains("toolbar") { precondition(note.toolbar != nil, note.id) }
            guard let part = note.toolbar else { continue }
            precondition((part.direction == nil) == short.contains(part), note.id)
        }
        precondition(notes.filter { $0.toolbar?.direction != nil }.map(\.id) == ["keys", "trackpad", "overview", "shortcuts"])
        checkCatalog()
        precondition(ReleaseNote.Tag.allCases.allSatisfy { !$0.title.isEmpty })

        func found(_ text: String) -> [String] { ReleaseNotes.search(text).flatMap(\.notes).map(\.id) }
        for text in ["", "  \n"] { precondition(found(text) == notes.map(\.id)) }
        precondition(found("PAIR") == found("pair") && found("pair").contains("pair"))
        precondition(found("Pàir Mác") == ["pair"])
        precondition(found("  covering the picture ") == ["trackpad"])
        precondition(found("needs pairing") == ["adaptive", "audio"])
        precondition(found("apple watch") == ["watch"])
        precondition(ReleaseNotes.search("zzqx").isEmpty)
        print("\(notes.count) notes in \(all.count) release: lengths, order, tags and search passed")
    }
}
