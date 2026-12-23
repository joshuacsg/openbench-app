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
    /// A date and number belong only to an uploaded build.
    enum ID: Hashable {
        case sinceBuild29
        case build(String, year: Int, month: Int)
    }

    let id: ID
    var notes: [ReleaseNote]

    var title: String {
        switch id {
        case .sinceBuild29:
            return String(localized: "Changes since build 29")
        case let .build(number, year, month):
            let date = Calendar(identifier: .gregorian).date(from: DateComponents(year: year, month: month, day: 15)) ?? .now
            return String(localized: "Build \(number) · \(date.formatted(.dateTime.month(.wide).year()))")
        }
    }
}

enum ReleaseNotes {
    // Newest first. A change that adds something people can see adds its entry
    // in the same commit. Say where to find it, naming the toolbar part so that
    // people with the short toolbar get there too. Keep the latest six releases.
    static var all: [Release] { [
        Release(id: .sinceBuild29, notes: [
            ReleaseNote(id: "verified", title: String(localized: "Verified Mac"),
                        detail: String(localized: "FastPort now checks that the picture comes from the Mac you paired. Tap the connection status to see the result. Still use a trusted network."),
                        toolbar: .status,
                        tags: [.pairing]),
            ReleaseNote(id: "frozen", title: String(localized: "Picture paused. Input stopped."),
                        detail: String(localized: "When the picture is out of date, taps and keys no longer reach the Mac. Tap Resume on the card once the picture is current.")),
            ReleaseNote(id: "target", title: String(localized: "Check where your text goes"),
                        detail: String(localized: "Review text names the app and window it types into, and stops if they change. Open the paperclip menu, then Type or dictate."),
                        toolbar: .send,
                        tags: [.pairing]),
            ReleaseNote(id: "layout", title: String(localized: "Match the Mac’s keyboard layout"),
                        detail: String(localized: "The key deck and shortcuts can follow your Mac’s layout. Open Controls, then Keyboard and clipboard. Update FastPort Host first."),
                        toolbar: .actions,
                        tags: [.pairing]),
            ReleaseNote(id: "save", title: String(localized: "Save to Mac"),
                        detail: String(localized: "Pick files in the paperclip menu, then save them to one folder on the Mac. Choose that folder first, under Files from viewer in FastPort Host."),
                        toolbar: .send,
                        tags: [.pairing]),
            ReleaseNote(id: "fetch", title: String(localized: "Get file from Mac"),
                        detail: String(localized: "Select one file in Finder, then open the paperclip menu. First turn on Let the viewer request files selected in Finder in FastPort Host."),
                        toolbar: .send,
                        tags: [.pairing]),
            ReleaseNote(id: "toolbar", title: String(localized: "Choose your toolbar"),
                        detail: String(localized: "In Controls, set Toolbar to Essential or All controls. Customize toolbar hides and reorders the buttons of the full toolbar."),
                        toolbar: .actions),
            ReleaseNote(id: "thumb", title: String(localized: "Use one thumb"),
                        detail: String(localized: "In Controls, Thumb controls adds a scroll strip and a Right-click button. Precision nudge moves the pointer one Mac point at a time."),
                        toolbar: .actions),
            ReleaseNote(id: "resize", title: String(localized: "Resize Mac to fit"),
                        detail: String(localized: "A temporary display no longer resizes when you rotate. Use the button on the picture, or tap the connection status for Resize automatically."),
                        toolbar: .status,
                        tags: [.pairing]),
            ReleaseNote(id: "resume", title: String(localized: "Resume listening"),
                        detail: String(localized: "If Mac audio stops unexpectedly, a card on the picture says why and lets you start it again. It never turns the microphone on."),
                        tags: [.pairing]),
            ReleaseNote(id: "menus", title: String(localized: "Search app menus"),
                        detail: String(localized: "Tap the Command symbol and type at least two letters. First turn on Let paired viewers search app menus in FastPort Host."),
                        toolbar: .actions,
                        tags: [.pairing]),
            ReleaseNote(id: "check", title: String(localized: "Run remote check"),
                        detail: String(localized: "Before you leave, test the picture and the paired link. Open Remote check… in FastPort Host, then tap the connection status here."),
                        toolbar: .status,
                        tags: [.pairing]),
            ReleaseNote(id: "darken", title: String(localized: "Darken the Mac’s screens"),
                        detail: String(localized: "With a temporary display, tap the connection status to cover them in black. This does not lock the Mac. Allow it first in FastPort Host."),
                        toolbar: .status,
                        tags: [.pairing]),
            ReleaseNote(id: "power", title: String(localized: "Lock and sleep"),
                        detail: String(localized: "Allow each action in FastPort Host, then tap the connection status to request it. Check that the Mac locked. FastPort can’t confirm it."),
                        toolbar: .status,
                        tags: [.pairing]),
            ReleaseNote(id: "compare", title: String(localized: "Compare with an earlier view"),
                        detail: String(localized: "In Overview and zoom, tap the bookmark to remember one picture for 8 hours. Later, compare it with the current picture."),
                        toolbar: .actions),
            ReleaseNote(id: "report", title: String(localized: "Support report"),
                        detail: String(localized: "After a failed connection, tap Prepare report… to see which step failed. Nothing is sent until you copy or share it. It is also in Settings.")),
        ]),
        Release(id: .build("29", year: 2026, month: 12), notes: [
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
