import Foundation

struct DictationEntry: Codable, Equatable, Identifiable {
    let id: UUID
    var date: Date
    let text: String
}

enum HistoryRetention: String, CaseIterable, Identifiable {
    case session, day, week, month
    var id: Self { self }
    var seconds: TimeInterval? {
        switch self {
        case .session: nil
        case .day: 86_400
        case .week: 7 * 86_400
        case .month: 30 * 86_400
        }
    }
}

/// Sent voice drafts on this device. Nothing is written unless the person picks
/// a period. No Mac name, app or delivery claim is kept.
@MainActor
final class DictationHistory: ObservableObject {
    /// File access, replaced in tests to simulate a locked device or full disk.
    struct Files {
        var read: (URL) throws -> Data = { try Data(contentsOf: $0) }
        var write: (Data, URL) throws -> Void = { data, url in
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: [.atomic, .completeFileProtection])
        }
        var remove: (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }
        /// An atomic write replaces the file, so it loses this flag every time.
        var exclude: (URL) throws -> Void = { url in
            var url = url
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
        }
    }

    private struct Archive: Codable {
        static let current = 1
        var version = current
        let entries: [DictationEntry]
    }

    static let retentionKey = "dictation.history.retention"
    nonisolated static let maximumEntries = 100
    nonisolated static let maximumBytes = 512 * 1024

    @Published private(set) var entries: [DictationEntry] = []
    @Published private(set) var retention: HistoryRetention
    @Published private(set) var failed = false

    private let url: URL
    private let defaults: UserDefaults
    private let files: Files
    private let now: () -> Date
    /// The file exists but can't be read yet. Never write over it.
    private var locked = false

    private static weak var open: DictationHistory?

    /// One list for all open viewers, so two windows can't overwrite each
    /// other's file. It leaves memory with the last viewer.
    static func shared() -> DictationHistory {
        if let open { return open }
        let history = DictationHistory(directory: .applicationSupportDirectory)
        open = history
        return history
    }

    init(directory: URL, defaults: UserDefaults = .standard, files: Files = Files(),
         now: @escaping () -> Date = Date.init) {
        url = directory.appending(path: "dictation-history.json")
        self.defaults = defaults
        self.files = files
        self.now = now
        retention = defaults.string(forKey: Self.retentionKey).flatMap(HistoryRetention.init) ?? .session
        load()
    }

    /// Sending the same text again moves it to the top.
    func record(_ text: String) {
        guard !text.isEmpty else { return }
        entries.removeAll { $0.text == text }
        entries.insert(DictationEntry(id: UUID(), date: now(), text: text), at: 0)
        prune()
        save()
    }

    /// Call when the list opens and when protected data becomes available.
    func refresh() {
        if locked { load() } else if prune() { save() }
    }

    func remove(_ ids: Set<UUID>) {
        change { $0.removeAll { ids.contains($0.id) } }
    }

    func clear() {
        change(everything: true) { $0 = [] }
    }

    func keep(_ period: HistoryRetention) {
        let previous = retention
        retention = period
        defaults.set(period.rawValue, forKey: Self.retentionKey)
        change(everything: period == .session) { _ in }
        if failed {
            retention = previous
            defaults.set(previous.rawValue, forKey: Self.retentionKey)
        }
    }

    /// Entries only leave the list once they have left the file.
    private func change(everything: Bool = false, _ edit: (inout [DictationEntry]) -> Void) {
        let previous = entries
        edit(&entries)
        prune()
        save(everything: everything)
        if failed { entries = previous }
    }

    @discardableResult
    private func prune() -> Bool {
        let previous = entries
        let date = now()
        if let period = retention.seconds {
            for index in entries.indices where entries[index].date > date { entries[index].date = date }
            entries.removeAll { date.timeIntervalSince($0.date) > period }
        }
        entries = Array(entries.prefix(Self.maximumEntries))
        var bytes = 0
        entries = Array(entries.prefix { bytes += $0.text.utf8.count + 100; return bytes <= Self.maximumBytes })
        return entries != previous
    }

    private func load() {
        guard retention != .session else {
            // Left over from an interrupted change. The choice was to keep nothing.
            try? files.remove(url)
            return
        }
        let data: Data
        do {
            data = try files.read(url)
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            locked = false
            return
        } catch {
            locked = true
            return
        }
        locked = false
        guard let archive = try? JSONDecoder().decode(Archive.self, from: data),
              archive.version == Archive.current else {
            // A format this version can't read is one it can't expire either.
            try? files.remove(url)
            if !entries.isEmpty { save() }
            return
        }
        let known = Set(entries.map(\.text))
        let merged = entries + archive.entries.filter { !known.contains($0.text) }
        entries = merged.sorted { $0.date > $1.date }
        prune()
        if entries != archive.entries { save() }
    }

    /// `everything` also deletes a file that can't be read yet.
    private func save(everything: Bool = false) {
        failed = false
        if locked && !everything { return }
        do {
            guard retention != .session, !entries.isEmpty else {
                do { try files.remove(url) } catch CocoaError.fileNoSuchFile {}
                locked = false
                return
            }
            try files.write(JSONEncoder().encode(Archive(entries: entries)), url)
            do { try files.exclude(url) } catch {
                // Better no file than one that ends up in a backup.
                try? files.remove(url)
                throw error
            }
        } catch {
            failed = true
        }
    }
}
