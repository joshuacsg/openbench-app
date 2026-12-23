import Foundation

/// The three file features this Mac offers. Each has its own switch, and each
/// turns it off in `pairingEnded`.
@MainActor
final class HostFileTransfers {
    static let shared = HostFileTransfers()

    let inbox: FileInboxFeature
    let fetch: FileFetchFeature
    let jobs: SharedJobFeature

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
    }
}
