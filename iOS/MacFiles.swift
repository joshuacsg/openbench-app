import SwiftUI

/// Files to and from the paired Mac. One object for the viewer to hold, so a
/// transfer's progress redraws its own sheet and not the whole picture.
@MainActor
final class MacFiles: ObservableObject {
    let saver = FileSaver()
    let fetcher = FileFetcher()
    let job = SharedJobModel()
    @Published private(set) var canFetch = false
    @Published var fetching = false

    func connect(_ companion: ViewerCompanion, key: String) {
        saver.open(mac: key)
        saver.send = { [weak companion] in companion?.send($0, to: FileSaver.feature) ?? false }
        fetcher.send = { [weak companion] in companion?.send($0, to: FileFetcher.feature) ?? false }
        job.send = { [weak companion] in companion?.send($0, to: SharedJobModel.feature) ?? false }
        let announce: (String) -> Void = { UIAccessibility.post(notification: .announcement, argument: $0) }
        saver.announce = announce
        fetcher.announce = announce
        companion.onFeature(FileSaver.feature) { [weak self] in self?.saver.receive($0) }
        companion.onFeature(FileFetcher.feature) { [weak self] payload in
            guard let self else { return }
            self.fetcher.receive(payload)
            if self.canFetch != self.fetcher.offered { self.canFetch = self.fetcher.offered }
        }
        companion.onFeature(SharedJobModel.feature) { [weak self] in self?.job.receive($0) }
    }

    func disconnect(_ companion: ViewerCompanion) {
        for name in [FileSaver.feature, FileFetcher.feature, SharedJobModel.feature] { companion.onFeature(name, nil) }
        fetcher.close()
        fetching = false
    }

    /// The menu action, or nil while the Mac doesn't answer requests.
    var request: (() -> Void)? {
        guard canFetch else { return nil }
        return { [weak self] in self?.fetch() }
    }

    private func fetch() {
        fetcher.askForSelection()
        fetching = true
    }
}
