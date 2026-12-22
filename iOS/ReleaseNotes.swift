import Foundation

struct ReleaseNote: Identifiable {
    enum Tag: CaseIterable {
        case pairing, iPad, watch
        var title: String {
            switch self {
            case .pairing: String(localized: "Needs pairing")
            case .iPad: "iPad"
            case .watch: "Apple Watch"
            }
        }
    }

    let id: String
    let title: String
    let detail: String
    /// The part of the stream toolbar that `detail` points to.
    var toolbar: ToolbarPart?
    var tags: [Tag] = []

    func matches(_ term: String) -> Bool {
        ([title, detail, toolbar?.direction].compactMap { $0 } + tags.map(\.title)).contains { $0.localizedStandardContains(term) }
    }
}

struct Release: Identifiable {
    /// The build people saw this in. App Store Connect assigns numbers at
    /// upload, so never use it to decide whether this install is current.
    let id: String
    let year: Int
    let month: Int
    var notes: [ReleaseNote]

    var title: String {
        let date = Calendar(identifier: .gregorian).date(from: DateComponents(year: year, month: month, day: 15)) ?? .now
        return String(localized: "Build \(id) · \(date.formatted(.dateTime.month(.wide).year()))")
    }
}

enum ReleaseNotes {
    // Newest first. A change that adds something people can see adds its entry
    // in the same commit. Say where to find it, naming the toolbar part so that
    // people with the short toolbar get there too. Keep the latest six releases.
    static var all: [Release] { [
        Release(id: "29", year: 2026, month: 12, notes: [
            ReleaseNote(id: "pair", title: String(localized: "Pair Mac"),
                        detail: String(localized: "On the start screen, scan a code from your Mac to add audio, Mac menus and a temporary display.")),
            ReleaseNote(id: "practice", title: String(localized: "Practice gestures"),
                        detail: String(localized: "In Settings, try clicking, dragging and scrolling without connecting.")),
            ReleaseNote(id: "keys", title: String(localized: "Mac keys"),
                        detail: String(localized: "Tap Mac in the toolbar for letters, arrows and modifiers such as Command. Drag the handle to resize them."),
                        toolbar: .actions),
            ReleaseNote(id: "trackpad", title: String(localized: "Separate trackpad"),
                        detail: String(localized: "Turn it on in the toolbar or in Controls to aim without covering the picture."),
                        toolbar: .actions),
            ReleaseNote(id: "overview", title: String(localized: "Overview and zoom"),
                        detail: String(localized: "Tap the map in the toolbar to zoom in, then drag on the overview to move around."),
                        toolbar: .actions),
            ReleaseNote(id: "shortcuts", title: String(localized: "Shortcuts for each app"),
                        detail: String(localized: "Tap the Command symbol in the toolbar to search, pin and edit shortcuts. A paired Mac adds the menus of its active app."),
                        toolbar: .actions),
            ReleaseNote(id: "send", title: String(localized: "Send photos, files and dictation"),
                        detail: String(localized: "Open the paperclip menu while connected. You review everything before it’s sent."),
                        toolbar: .send),
            ReleaseNote(id: "adaptive", title: String(localized: "Adaptive display"),
                        detail: String(localized: "Tap the connection status to add a temporary display sized for this screen. The Mac must support virtual displays."),
                        toolbar: .status,
                        tags: [.pairing]),
            ReleaseNote(id: "audio", title: String(localized: "Listen to Mac audio"),
                        detail: String(localized: "Tap the connection status to play your Mac’s sound here. Quiet on Mac needs macOS 14.2 or later."),
                        toolbar: .status,
                        tags: [.pairing]),
            ReleaseNote(id: "monitor", title: String(localized: "External monitor"),
                        detail: String(localized: "Connect a monitor to your iPad, then use the monitor menu in the toolbar to rotate or arrange displays."),
                        toolbar: .externalDisplay,
                        tags: [.iPad]),
            ReleaseNote(id: "watch", title: String(localized: "Apple Watch controls"),
                        detail: String(localized: "Allow them in Settings, then change slides or open Mission Control from your wrist."),
                        tags: [.watch]),
            ReleaseNote(id: "protection", title: String(localized: "Viewer protection"),
                        detail: String(localized: "In Settings, require Face ID, Touch ID or your passcode before your saved Macs appear.")),
        ]),
    ] }

    static func search(_ text: String, in releases: [Release] = all) -> [Release] {
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return releases }
        return releases.compactMap { release in
            var found = release
            found.notes = release.notes.filter { $0.matches(term) }
            return found.notes.isEmpty ? nil : found
        }
    }
}

#if os(iOS)
import SwiftUI

struct ReleaseNotesView: View {
    @State private var search = ""

    var body: some View {
        let releases = ReleaseNotes.search(search)
        List(releases) { release in
            Section(release.title) {
                ForEach(release.notes) { note in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(note.title).font(.headline)
                        Text(note.detail).font(.subheadline).foregroundStyle(.secondary)
                        if let direction = note.toolbar?.direction {
                            Text(direction).font(.subheadline).foregroundStyle(.secondary)
                        }
                        ForEach(note.tags, id: \.self) { tag in
                            Text(tag.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tint)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 2)
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .overlay {
            if releases.isEmpty { ContentUnavailableView.search(text: search) }
        }
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always))
        .navigationTitle("What’s new")
        .navigationBarTitleDisplayMode(.inline)
    }
}
#endif
