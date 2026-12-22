import Foundation

@main
enum ReleaseNotesTests {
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
