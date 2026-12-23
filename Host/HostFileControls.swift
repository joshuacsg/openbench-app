import AppKit
import Combine
import SwiftUI

/// The three file features this Mac offers. Each has its own switch, and
/// revoking the pairing turns all of them off.
@MainActor
final class HostFileTransfers {
    static let shared = HostFileTransfers()

    let inbox: FileInboxFeature
    let fetch: FileFetchFeature
    let jobs: SharedJobFeature
    private var pairing: AnyCancellable?

    init(defaults: UserDefaults = .standard, journal: URL? = nil, finder: (any FileSelectionSource)? = nil,
         outbox: FileOutbox = FileOutbox(), windows: (any JobWindowSource)? = nil, now: @escaping () -> Date = { Date() }) {
        inbox = FileInboxFeature(defaults: defaults, journal: journal ?? URL.applicationSupportDirectory
            .appending(path: "FastPort Host/saved-files.json"))
        fetch = FileFetchFeature(finder: finder ?? FinderSelection(), defaults: defaults, outbox: outbox)
        jobs = SharedJobFeature(fetch: fetch, windows: windows ?? AccessibilityWindows(), now: now)
    }

    func install(on companion: HostCompanion) {
        companion.register(inbox)
        companion.register(fetch)
        companion.register(jobs)
        // A new pairing must not inherit what the owner allowed the old one.
        // The value at launch is not a change: a locked Keychain also reads as off.
        // Turning on later means a new key, even when the old one was never revoked.
        pairing = companion.$enabled.removeDuplicates().dropFirst().sink { [weak self] _ in self?.withdraw() }
    }

    private func withdraw() {
        jobs.end()
        fetch.allowFinder(false)
        inbox.choose(nil)
    }
}

/// "Files from viewer", the Finder switch and the shared job, in the menu.
struct HostFileControls: View {
    @ObservedObject var companion: HostCompanion
    @ObservedObject private var inbox: FileInboxFeature
    @ObservedObject private var fetch: FileFetchFeature
    private let jobs: SharedJobFeature
    @State private var unsafeDisk = false

    init(companion: HostCompanion, files: HostFileTransfers? = nil) {
        self.companion = companion
        let files = files ?? .shared
        (inbox, fetch, jobs) = (files.inbox, files.fetch, files.jobs)
    }

    var body: some View {
        if companion.enabled {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Label("Files from viewer", systemImage: "tray.and.arrow.down").font(.caption.weight(.medium))
                    Spacer()
                    if inbox.folder != nil {
                        Button("Change") { chooseFolder() }
                        Button("Turn off") { inbox.choose(nil); unsafeDisk = false }
                    } else {
                        Button("Choose folder…") { chooseFolder() }
                    }
                }
                .controlSize(.small)
                if let folder = inbox.folder {
                    if inbox.usable {
                        note("Saved in \(folder.name). Files are never opened or replaced.")
                    } else {
                        note("This folder was moved or can’t be written to. Choose it again.").foregroundStyle(.orange)
                    }
                }
                if unsafeDisk { note("This disk can’t protect files from being replaced. Choose a folder on another disk.").foregroundStyle(.orange) }
                if let name = inbox.lastSaved { note("Last saved: \(name)") }

                Toggle("Let the viewer request files selected in Finder",
                       isOn: Binding(get: { fetch.finderAllowed }, set: fetch.allowFinder))
                    .toggleStyle(.checkbox)
                    .disabled(fetch.askingPermission)
                if let text = fetch.note { Text(text).font(.caption2).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }

                HostJobControls(jobs: jobs)
            }
        }
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Choose")
        panel.message = String(localized: "Files the paired viewer sends are saved in this folder.")
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url, let folder = ApprovedFolder(url) else { return }
        unsafeDisk = !folder.savesSafely
        if !unsafeDisk { inbox.choose(folder) }
    }
}
