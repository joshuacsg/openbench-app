// The real outbox, the real feature and the real phone side, with a fixed
// selection. Finder itself is never asked: that would bring up a permission prompt.
import AppKit
import Darwin
import Foundation

private struct Failure: Error, CustomStringConvertible { let description: String }

private func check(_ condition: Bool, _ message: String, line: Int = #line) throws {
    if !condition { throw Failure(description: "line \(line): \(message)") }
}

private func bytes(_ count: Int, seed: UInt64 = 1) -> Data {
    var state = seed &* 0x9E37_79B9_7F4A_7C15 | 1
    var data = Data(count: count)
    data.withUnsafeMutableBytes { buffer in
        for index in buffer.indices {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            buffer[index] = UInt8(truncatingIfNeeded: state)
        }
    }
    return data
}

/// Connects the outbox to the phone's fetcher through their real messages.
@MainActor
private final class Transfer {
    let outbox: FileOutbox
    let fetcher: FileFetcher
    let copies: URL
    var url: URL
    var sentBytes = 0
    private(set) var queue: [FileFetchRequest] = []
    var beforeAcknowledgement: ((Int64) -> Void)?

    init(_ url: URL, _ outbox: FileOutbox = FileOutbox()) {
        self.url = url
        self.outbox = outbox
        copies = FileManager.default.temporaryDirectory.appendingPathComponent("copies-\(UUID().uuidString)")
        fetcher = FileFetcher(folder: copies)
        fetcher.send = { [weak self] in self?.queue.append($0); return true }
    }

    func deliver(_ replies: [FileFetchReply]) throws {
        for reply in replies {
            if case .chunk(_, _, let bytes) = reply { sentBytes += bytes.count }
            fetcher.receive(try JSONEncoder().encode(reply))
        }
    }

    func review() async throws {
        fetcher.ask { true }
        switch await outbox.offer(url) {
        case .success(let offer): try deliver([.offer(offer)])
        case .failure(let reason): try deliver([.refused(reason)])
        }
    }

    /// Runs until nothing is left to do, or until `limit` bytes were acknowledged.
    func run(limit: Int64 = .max) async throws {
        while !queue.isEmpty {
            if case .ack(_, let offset)? = queue.first {
                if offset >= limit { return }
                beforeAcknowledgement?(offset)
            }
            switch queue.removeFirst() {
            case .confirm(let id): try deliver(await outbox.begin(id, current: url))
            case .ack(let id, let offset): try deliver(await outbox.acknowledge(id, offset))
            case .cancel(let id): await outbox.cancel(id)
            case .hello, .request: break
            }
        }
    }

    var copy: URL? { if case .ready(_, let url) = fetcher.phase { url } else { nil } }
    var failure: FileRefusal? { if case .failed(let reason) = fetcher.phase { reason } else { nil } }
    var leftovers: Bool { FileManager.default.fileExists(atPath: copies.path) }
}

private final class FixedSelection: FileSelectionSource {
    var permitted = true
    var prompts = 0
    var answers: [Result<URL, FileRefusal>] = []
    func allowed(asking: Bool) async -> Bool {
        if asking { prompts += 1 }
        return permitted
    }
    func selected() async -> Result<URL, FileRefusal> { answers.count > 1 ? answers.removeFirst() : answers[0] }
}

@main @MainActor
private enum FileOutboxTests {
    static let root = FileManager.default.temporaryDirectory.appendingPathComponent("outbox-\(UUID().uuidString)")

    static func main() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try await copies()
        try await changes()
        try await offers()
        try await refusals()
        try await interruptions()
        try finderAnswers()
        try await permission()
        print("File outbox passed (9 copies, 40 changed files, offers, refusals, interruptions)")
    }

    static func file(_ name: String, _ data: Data) throws -> URL {
        let url = root.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    static func copies() async throws {
        let chunk = FileTransfer.chunk
        let files: [(String, Int)] = [("empty.txt", 0), ("one.bin", 1), ("chunk.bin", chunk), ("more.bin", chunk + 1),
                                      (String(repeating: "n", count: 251) + ".pdf", 5_000), ("Résumé 👋.pdf", 70_000),
                                      ("noextension", 300_000), ("movie.mov", 5_000_000), ("large.zip", 50 * 1024 * 1024)]
        for (index, (name, size)) in files.enumerated() {
            let data = bytes(size, seed: UInt64(index + 1))
            let source = try file(name, data)
            let before = FileIdentity.current(source.path)
            let transfer = Transfer(source)
            try await transfer.review()
            guard case .review(let offer) = transfer.fetcher.phase else { throw Failure(description: "no offer for \(name)") }
            try check(offer.size == Int64(size) && offer.name == source.lastPathComponent, "offer for \(name)")
            try check(!String(describing: offer).contains(root.lastPathComponent), "the offer reveals the folder")
            try await transfer.run()
            try check(transfer.sentBytes == 0 && !transfer.leftovers, "contents sent before the confirmation")
            transfer.fetcher.confirm()
            try await transfer.run()
            guard let copy = transfer.copy else { throw Failure(description: "\(name): \(transfer.fetcher.phase)") }
            try check(FileTransfer.digest(try Data(contentsOf: copy)) == FileTransfer.digest(data), "\(name) differs")
            try check(transfer.sentBytes == size && FileIdentity.current(source.path) == before, "\(name) was changed on the Mac")
            transfer.fetcher.receive(nil)
            try check(FileManager.default.fileExists(atPath: copy.path), "a verified copy no longer needs the Mac")
            transfer.fetcher.close()
            try check(!transfer.leftovers && transfer.fetcher.phase == .idle, "copy survived closing")
        }
    }

    /// Four ways to change a file halfway, ten times each.
    static func changes() async throws {
        let size = FileTransfer.chunk * 6
        for round in 0..<10 {
            for kind in ["append", "truncate", "replace", "rewrite"] {
                let source = try file("changing.log", bytes(size, seed: UInt64(round + 1)))
                let transfer = Transfer(source)
                try await transfer.review()
                transfer.fetcher.confirm()
                let moment = Int64(FileTransfer.chunk * (round % 6 + 1))
                transfer.beforeAcknowledgement = { offset in
                    guard offset == moment else { return }
                    let fd = open(source.path, O_WRONLY)
                    defer { close(fd) }
                    switch kind {
                    case "append": pwrite(fd, "x", 1, off_t(size))
                    case "truncate": ftruncate(fd, off_t(size - 1))
                    case "replace":
                        let other = source.path + ".new"
                        try? bytes(size, seed: 77).write(to: URL(fileURLWithPath: other))
                        rename(other, source.path)
                    default:
                        // Same size, and the old modification time put back.
                        var info = stat()
                        fstat(fd, &info)
                        pwrite(fd, "xyz", 3, 0)
                        futimes(fd, [timeval(tv_sec: info.st_mtimespec.tv_sec, tv_usec: 0),
                                     timeval(tv_sec: info.st_mtimespec.tv_sec, tv_usec: 0)])
                    }
                }
                try await transfer.run()
                try check(transfer.failure == .changed && !transfer.leftovers,
                          "\(kind) at \(moment), round \(round): \(transfer.fetcher.phase)")
            }
        }
    }

    static func offers() async throws {
        let source = try file("offer.txt", bytes(100))
        let other = try file("other.txt", bytes(100))
        let clock = Clock()
        let outbox = FileOutbox(now: { clock.date })
        func reason(_ replies: [FileFetchReply]) -> FileRefusal? {
            if case .aborted(_, let reason)? = replies.last { reason } else { nil }
        }
        func offer() async throws -> FileOffer { try await outbox.offer(source).get() }
        try check(reason(await outbox.begin(UUID(), current: source)) == .expired, "invented ID")
        let first = try await offer()
        try check(reason(await outbox.begin(first.id, current: other)) == .selectionChanged, "another file was confirmed")
        try check(reason(await outbox.begin(first.id, current: source)) == .expired, "refused offer reused")
        let late = try await offer()
        clock.date += 61
        try check(reason(await outbox.begin(late.id, current: source)) == .expired, "expired offer")
        let edited = try await offer()
        try bytes(100, seed: 9).write(to: source)
        try check(reason(await outbox.begin(edited.id, current: source)) == .changed, "edited between review and confirmation")
        let replaced = try await offer()
        _ = try await offer()
        try check(reason(await outbox.begin(replaced.id, current: source)) == .expired, "an older offer still worked")
        let good = try await offer()
        guard case .chunk? = await outbox.begin(good.id, current: source).first else { throw Failure(description: "no chunk") }
        guard case .failure(.busy) = await outbox.offer(other) else { throw Failure(description: "two transfers at once") }
        try check(reason(await outbox.acknowledge(good.id, 7)) == .stopped, "invented acknowledgement")
        try check(await !outbox.busy, "still busy")
    }

    static func refusals() async throws {
        func reason(_ url: URL) async -> FileRefusal? {
            if case .failure(let reason) = await FileOutbox().offer(url) { reason } else { nil }
        }
        let source = try file("real.txt", bytes(10))
        let folder = root.appendingPathComponent("Folder", isDirectory: true)
        let package = root.appendingPathComponent("Tool.app", isDirectory: true)
        for url in [folder, package] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        let link = root.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        let alias = root.appendingPathComponent("alias")
        try URL.writeBookmarkData(source.bookmarkData(options: .suitableForBookmarkFile), to: alias)
        let pipe = root.appendingPathComponent("pipe")
        mkfifo(pipe.path, 0o600)
        for url in [folder, package, link, alias, pipe] {
            try check(await reason(url) == .unsupported, "\(url.lastPathComponent): \(String(describing: await reason(url)))")
        }
        try check(await reason(root.appendingPathComponent("gone")) == .missing, "missing file")
        let sparse = root.appendingPathComponent("huge.bin")
        let fd = open(sparse.path, O_WRONLY | O_CREAT, 0o600)
        ftruncate(fd, off_t(FileTransfer.fetchLimit + 1))
        close(fd)
        try check(await reason(sparse) == .tooLarge, "size limit")
        // Only the system can set this flag, so test the decision itself.
        try check(FileOutbox.refusal(mode: S_IFREG, flags: UInt32(SF_DATALESS), size: 1) == .notDownloaded &&
                  FileOutbox.refusal(mode: S_IFREG, flags: 0, size: 1) == nil, "dataless file")
    }

    static func interruptions() async throws {
        let size = Int64(FileTransfer.chunk * 100)
        let source = try file("long.bin", bytes(Int(size)))
        for percent in [0, 50, 99] {
            for ending in ["lost", "stopped", "aborted"] {
                let transfer = Transfer(source)
                try await transfer.review()
                transfer.fetcher.confirm()
                try await transfer.run(limit: max(1, size * Int64(percent) / 100))
                try check(transfer.leftovers, "no partial copy to remove at \(percent)%")
                switch ending {
                case "lost": transfer.fetcher.receive(nil)
                case "stopped": transfer.fetcher.close()
                default: try transfer.deliver(await transfer.outbox.abort(.ended))
                }
                try check(!transfer.leftovers && transfer.copy == nil, "partial copy after \(ending) at \(percent)%")
            }
        }
        // A wrong checksum, a gap and too many bytes are never shown as a copy.
        for bad in 0..<3 {
            let transfer = Transfer(source)
            let offer = FileOffer(id: UUID(), name: "x", type: "public.data", size: 4, modified: Date(), lifetime: 60)
            transfer.fetcher.ask { true }
            try transfer.deliver([.offer(offer)])
            transfer.fetcher.confirm()
            switch bad {
            case 0: try transfer.deliver([.chunk(id: offer.id, offset: 0, bytes: bytes(4)), .finish(id: offer.id, sha256: Data(count: 32))])
            case 1: try transfer.deliver([.chunk(id: offer.id, offset: 1, bytes: bytes(3))])
            default: try transfer.deliver([.chunk(id: offer.id, offset: 0, bytes: bytes(5))])
            }
            try check(transfer.failure == .damaged && !transfer.leftovers, "damaged copy \(bad): \(transfer.fetcher.phase)")
        }
    }

    /// Finder's answer has a documented shape. Build it instead of asking Finder.
    static func finderAnswers() throws {
        let one = NSAppleEventDescriptor.list()
        let source = root.appendingPathComponent("real.txt")
        one.insert(NSAppleEventDescriptor(fileURL: source), at: 1)
        try check(try FinderSelection.single(one).get().lastPathComponent == "real.txt", "single selection")
        let two = NSAppleEventDescriptor.list()
        for index in 1...2 { two.insert(NSAppleEventDescriptor(fileURL: source), at: index) }
        guard case .failure(.severalSelected) = FinderSelection.single(two),
              case .failure(.nothingSelected) = FinderSelection.single(.list()),
              case .failure(.nothingSelected) = FinderSelection.single(nil) else { throw Failure(description: "selection count") }
        let request = FinderSelection.request()
        try check(request.eventClass == AEEventClass(kAECoreSuite) && request.eventID == AEEventID(kAEGetData) &&
                  request.paramDescriptor(forKeyword: keyDirectObject)?.descriptorType == DescType(typeObjectSpecifier),
                  "Apple event shape")
    }

    /// The switch is the only thing that may ask macOS for Automation access.
    static func permission() async throws {
        // A path keeps the value in the temporary folder, out of this Mac's preferences.
        guard let defaults = UserDefaults(suiteName: root.appendingPathComponent("defaults").path) else {
            throw Failure(description: "defaults")
        }
        let finder = FixedSelection()
        finder.answers = [.failure(.nothingSelected)]
        let feature = FileFetchFeature(finder: finder, defaults: defaults)
        try check(!feature.finderAllowed && finder.prompts == 0, "must start off without a prompt")
        finder.permitted = false
        feature.allowFinder(true)
        try await until { !feature.askingPermission }
        try check(!feature.finderAllowed && finder.prompts == 1 && feature.note != nil, "denied permission left the switch on")
        finder.permitted = true
        feature.allowFinder(true)
        try await until { !feature.askingPermission }
        try check(feature.finderAllowed && finder.prompts == 2 && feature.note == nil, "granted permission")
        try check(FileFetchFeature(finder: finder, defaults: defaults).finderAllowed && finder.prompts == 2, "relaunch")
        feature.allowFinder(false)
        try check(!FileFetchFeature(finder: finder, defaults: defaults).finderAllowed, "turned off")
    }

    static func until(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        try check(condition(), "timed out")
    }
}

private final class Clock: @unchecked Sendable { var date = Date() }
