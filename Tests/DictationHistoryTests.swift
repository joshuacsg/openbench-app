// Real files in a temporary directory, a fake clock and a private defaults suite.
import Foundation

@main
private enum DictationHistoryTests {
    static let sentinel = "sentinel-4f1c draft"

    @MainActor
    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appending(path: "dictation-\(UUID().uuidString)")
        let suite = "dictation-history-tests-\(UUID().uuidString)"
        let defaults: UserDefaults
        var date = Date(timeIntervalSince1970: 1_800_000_000)
        var file: URL { directory.appending(path: "dictation-history.json") }

        init() { defaults = UserDefaults(suiteName: suite)! }

        func open(_ files: DictationHistory.Files = .init()) -> DictationHistory {
            DictationHistory(directory: directory, defaults: defaults, files: files, now: { [unowned self] in date })
        }

        var bytes: Data {
            let found = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)
            return (found?.allObjects as? [URL] ?? []).compactMap { try? Data(contentsOf: $0) }.reduce(Data(), +)
        }

        var holdsSentinel: Bool { bytes.range(of: Data(sentinel.utf8)) != nil }

        func close() {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }
    }

    @MainActor static func main() throws {
        for test in [defaultKeepsNothing, periods, deletion, limits, corrupt, clock, failures] {
            let fixture = Fixture()
            defer { fixture.close() }
            try test(fixture)
        }
        try locked()
        print("Dictation history passed (retention, expiry, deletion, limits, corrupt and locked files, backup flag)")
    }

    @MainActor private static func defaultKeepsNothing(_ fixture: Fixture) {
        let history = fixture.open()
        precondition(history.retention == .session)
        history.record(sentinel)
        history.record("second")
        history.record(sentinel)
        precondition(history.entries.map(\.text) == [sentinel, "second"] && !history.failed)
        precondition(!FileManager.default.fileExists(atPath: fixture.directory.path))
        precondition(fixture.open().entries.isEmpty)
        fixture.defaults.set("forever", forKey: DictationHistory.retentionKey)
        precondition(fixture.open().retention == .session)
    }

    @MainActor private static func periods(_ fixture: Fixture) throws {
        for period in [HistoryRetention.day, .week, .month] {
            let start = fixture.date
            let history = fixture.open()
            history.record(sentinel) // In the session before the choice is made.
            history.keep(period)
            precondition(history.retention == period && fixture.holdsSentinel)
            let values = try fixture.file.resourceValues(forKeys: [.isExcludedFromBackupKey])
            precondition(values.isExcludedFromBackup == true)
            fixture.date = start.addingTimeInterval(period.seconds! - 1)
            let reopened = fixture.open()
            precondition(reopened.retention == period && reopened.entries.map(\.text) == [sentinel])
            // Both a running list and a fresh launch drop it, from the file too.
            fixture.date = start.addingTimeInterval(period.seconds! + 1)
            if period == .week { reopened.refresh() }
            precondition(fixture.open().entries.isEmpty && !fixture.holdsSentinel)
            precondition(!FileManager.default.fileExists(atPath: fixture.file.path))
        }
        // The flag survives the second atomic write.
        let history = fixture.open()
        history.record("one")
        history.record("two")
        let values = try fixture.file.resourceValues(forKeys: [.isExcludedFromBackupKey])
        precondition(values.isExcludedFromBackup == true)
    }

    @MainActor private static func deletion(_ fixture: Fixture) {
        let history = fixture.open()
        history.keep(.week)
        history.record(sentinel)
        history.record("keep me")
        history.remove([history.entries[1].id])
        precondition(history.entries.map(\.text) == ["keep me"] && !fixture.holdsSentinel)
        history.record(sentinel)
        history.keep(.session)
        precondition(history.entries.count == 2 && !FileManager.default.fileExists(atPath: fixture.file.path))
        history.keep(.month)
        precondition(fixture.holdsSentinel)
        history.clear()
        precondition(history.entries.isEmpty && history.retention == .month && !fixture.holdsSentinel)
        precondition(!FileManager.default.fileExists(atPath: fixture.file.path) && !history.failed)
    }

    @MainActor private static func limits(_ fixture: Fixture) {
        let history = fixture.open()
        history.keep(.week)
        for index in 0..<150 { fixture.date += 1; history.record("entry \(index)") }
        precondition(history.entries.count == 100 && history.entries.first?.text == "entry 149")
        precondition(history.entries.last?.text == "entry 50" && fixture.open().entries == history.entries)
        history.clear()
        for index in 0..<8 { fixture.date += 1; history.record("\(index)" + String(repeating: "x", count: 100_000)) }
        precondition(history.entries.count == 5 && history.entries.first?.text.first == "7")
        precondition(fixture.bytes.count < DictationHistory.maximumBytes)
    }

    @MainActor private static func corrupt(_ fixture: Fixture) throws {
        fixture.defaults.set("week", forKey: DictationHistory.retentionKey)
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)
        for bad in ["", "{", "[]", "{\"version\":2,\"entries\":[]}", "{\"version\":1}", "\u{0}\u{1}binary"] {
            try Data(bad.utf8).write(to: fixture.file)
            let history = fixture.open()
            precondition(history.entries.isEmpty && !history.failed)
            precondition(!FileManager.default.fileExists(atPath: fixture.file.path))
            history.record("fresh")
            precondition(fixture.open().entries.map(\.text) == ["fresh"])
        }
    }

    @MainActor private static func clock(_ fixture: Fixture) {
        let history = fixture.open()
        history.keep(.day)
        history.record(sentinel)
        fixture.date -= 10 * 86_400
        let earlier = fixture.open()
        precondition(earlier.entries.first?.date == fixture.date)
        fixture.date += 86_401
        precondition(fixture.open().entries.isEmpty && !fixture.holdsSentinel)
    }

    @MainActor private static func failures(_ fixture: Fixture) {
        let history = fixture.open()
        history.keep(.week)
        history.record(sentinel)
        var files = DictationHistory.Files()
        files.write = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        files.remove = { _ in throw CocoaError(.fileWriteNoPermission) }
        let stuck = fixture.open(files)
        stuck.clear()
        precondition(stuck.failed && stuck.entries.map(\.text) == [sentinel])
        stuck.keep(.session)
        precondition(stuck.failed && stuck.retention == .week && fixture.open().entries.count == 1)
        stuck.record("memory only")
        precondition(stuck.failed && stuck.entries.count == 2 && fixture.open().entries.count == 1)
        // A file that can't be kept out of backups is not kept.
        files = .init()
        files.exclude = { _ in throw CocoaError(.fileWriteUnknown) }
        let exposed = fixture.open(files)
        exposed.record("another")
        precondition(exposed.failed && !FileManager.default.fileExists(atPath: fixture.file.path))
    }

    @MainActor static func locked() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let before = fixture.open()
        before.keep(.week)
        before.record(sentinel)
        let original = fixture.bytes
        var available = false
        var files = DictationHistory.Files()
        files.read = {
            guard available else { throw CocoaError(.fileReadNoPermission) }
            return try Data(contentsOf: $0)
        }
        fixture.date += 60
        let history = fixture.open(files)
        precondition(history.entries.isEmpty)
        history.record("while locked")
        history.record("removed again")
        history.remove([history.entries[0].id])
        history.refresh()
        precondition(fixture.bytes == original && !history.failed)
        available = true
        history.refresh()
        precondition(history.entries.map(\.text) == ["while locked", sentinel])
        precondition(fixture.open().entries == history.entries)

        available = false
        let forgetful = fixture.open(files)
        forgetful.keep(.session)
        precondition(!forgetful.failed && !FileManager.default.fileExists(atPath: fixture.file.path))
    }
}
