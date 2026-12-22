import Combine
import SwiftUI

/// Files to and from the paired Mac. One object for the viewer to hold, so a
/// transfer's progress redraws its own sheet and not the whole picture.
@MainActor
final class MacFiles: ObservableObject {
    let saver: FileSaver
    let fetcher: FileFetcher
    let job = SharedJobModel()
    @Published private(set) var canFetch = false
    /// The Mac refuses file requests while it blocks remote input.
    @Published private(set) var blocked = false
    @Published var fetching = false
    private var greeting: AnyCancellable?
    private var greeted: Set<String> = []

    init(defaults: UserDefaults = .standard, fetcher: FileFetcher? = nil) {
        saver = FileSaver(defaults: defaults)
        self.fetcher = fetcher ?? FileFetcher()
    }

    func connect(_ companion: ViewerCompanion, key: String) {
        saver.open(mac: key)
        saver.send = { [weak companion] in companion?.send($0, to: FileSaver.feature) ?? false }
        fetcher.send = { [weak companion] in companion?.send($0, to: FileFetcher.feature) ?? false }
        job.send = { [weak companion] in companion?.send($0, to: SharedJobModel.feature, acting: $0.acts) ?? false }
        let announce: (String) -> Void = { UIAccessibility.post(notification: .announcement, argument: $0) }
        saver.announce = announce
        fetcher.announce = announce
        companion.onFeature(FileSaver.feature) { [weak self] payload in
            if payload == nil { self?.greeted.remove(FileSaver.feature) }
            self?.saver.receive(payload)
        }
        companion.onFeature(FileFetcher.feature) { [weak self] payload in
            guard let self else { return }
            if payload == nil { self.greeted.remove(FileFetcher.feature) }
            self.fetcher.receive(payload)
            if self.canFetch != self.fetcher.offered { self.canFetch = self.fetcher.offered }
        }
        companion.onFeature(SharedJobModel.feature) { [weak self] payload in
            if payload == nil { self?.greeted.remove(SharedJobModel.feature) }
            self?.job.receive(payload)
        }
        // The Mac waits for the first message, which it accepts only once attached.
        greeting = companion.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self, weak companion] _ in
            if let companion { self?.greet(companion) }
        }
        greet(companion)
    }

    private func greet(_ companion: ViewerCompanion) {
        if blocked != companion.viewOnly { blocked = companion.viewOnly }
        // The Mac refused these as well, so they are due again afterwards.
        guard !blocked else { greeted = []; return }
        func hello<Value: Encodable>(_ message: Value, _ name: String) {
            guard !greeted.contains(name), companion.send(message, to: name) else { return }
            greeted.insert(name)
        }
        hello(FileSaveRequest.hello, FileSaver.feature)
        hello(FileFetchRequest.hello, FileFetcher.feature)
        hello(SharedJobRequest.refresh, SharedJobModel.feature)
    }

    func disconnect(_ companion: ViewerCompanion) {
        for name in [FileSaver.feature, FileFetcher.feature, SharedJobModel.feature] { companion.onFeature(name, nil) }
        greeting = nil
        greeted = []
        fetcher.close()
        fetching = false
    }

    /// The menu action, or nil while the Mac doesn't answer requests.
    var request: (() -> Void)? {
        guard canFetch, !blocked else { return nil }
        return { [weak self] in self?.fetch() }
    }

    private func fetch() {
        fetcher.askForSelection()
        fetching = true
    }
}
