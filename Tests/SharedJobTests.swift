// The real shared job and the text the phone shows for it. Time is simulated,
// files are real, and no window on this Mac is touched.
import AppKit
import Darwin
import Foundation

private struct Failure: Error, CustomStringConvertible { let description: String }

private func check(_ condition: Bool, _ message: String, line: Int = #line) throws {
    if !condition { throw Failure(description: "line \(line): \(message)") }
}

private final class NoFinder: FileSelectionSource {
    func allowed(asking: Bool) async -> Bool { false }
    func selected() async -> Result<URL, FileRefusal> { .failure(.nothingSelected) }
}

@MainActor
private final class Windows: JobWindowSource {
    var allowed = true
    func windows() -> [JobWindow] { [] }
    func show(_ window: JobWindow) -> Bool { false }
}

@main @MainActor
private enum SharedJobTests {
    static let root = FileManager.default.temporaryDirectory.appendingPathComponent("job-\(UUID().uuidString)")
    static var clock = Date(timeIntervalSince1970: 1_800_000_000)

    static func main() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try quietIsNotFinished()
        try reports()
        try refusals()
        try await originals()
        try await expiry()
        print("Shared job passed (86,460 simulated seconds without a false finish, 3 originals, refusals, expiry)")
    }

    static func feature() -> (SharedJobFeature, FileFetchFeature) {
        let defaults = UserDefaults(suiteName: root.appendingPathComponent("defaults").path)!
        let fetch = FileFetchFeature(finder: NoFinder(), defaults: defaults)
        return (SharedJobFeature(fetch: fetch, windows: Windows(), interval: .milliseconds(20), now: { clock }), fetch)
    }

    /// Writes as if the job did it at the simulated time.
    static func write(_ data: Data, _ url: URL, append: Bool = false) throws {
        if append, let handle = try? FileHandle(forWritingTo: url) {
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
            try handle.close()
        } else { try data.write(to: url) }
        try FileManager.default.setAttributes([.modificationDate: clock], ofItemAtPath: url.path)
    }

    /// What the phone shows, through the same encoding as on the link.
    static func line(_ jobs: SharedJobFeature) throws -> String {
        guard let status = jobs.job?.status(now: clock) else { throw Failure(description: "no job") }
        let model = SharedJobModel()
        model.receive(try JSONEncoder().encode(SharedJobReply.job(status)))
        return model.line(at: model.receivedAt)
    }

    static func quietIsNotFinished() throws {
        let (jobs, _) = feature()
        let log = root.appendingPathComponent("build.log")
        try check(jobs.share(label: " Build ", file: log, hours: 24, window: nil) && jobs.job?.label == "Build", "share")
        try check(try line(jobs) == "No file yet." && !FileManager.default.fileExists(atPath: log.path), "before the first byte")
        var lines: Set<String> = []
        for _ in 0..<60 {
            try write(Data("line\n".utf8), log, append: true)
            lines.insert(try line(jobs))
            clock += 1
        }
        let grown = jobs.job?.status(now: clock).size
        try check(grown == 300, "size \(String(describing: grown))")
        for _ in 0..<1_440 {
            clock += 60
            lines.insert(try line(jobs))
        }
        try check(!lines.contains { $0.localizedCaseInsensitiveContains("finish") }, "claimed a finish: \(lines)")
        try check(try line(jobs).hasSuffix("The job may still be running."), try line(jobs))
        jobs.end()
    }

    static func reports() throws {
        let (jobs, _) = feature()
        let file = root.appendingPathComponent("render.txt")
        try check(!jobs.report(.finished), "a report without a job must be refused")
        jobs.share(label: "", file: file, hours: 1, window: nil)
        try check(jobs.job?.label == "render.txt", "empty label")
        try write(Data("done".utf8), file)
        try check(jobs.report(.finished), "report")
        try check(try line(jobs).hasPrefix("The job reported it finished at "), try line(jobs))
        // Metadata such as a Finder tag is not a change of the output.
        setxattr(file.path, "com.example.note", "x", 1, 0, 0)
        try check(try line(jobs).hasPrefix("The job reported it finished at "), "an attribute counted as a change")
        clock += 5
        try write(Data("!".utf8), file, append: true)
        try check(try line(jobs) == "Changed after the job reported finished.", try line(jobs))
        try check(jobs.report(.failed) && line(jobs).hasPrefix("The job reported it failed at "), "failure report")
        clock += 5
        try write(Data("?".utf8), file, append: true)
        try check(try line(jobs).hasPrefix("The job reported it failed at "), "the failure vanished when the file changed")
        // The tool deletes its partial output, or never made one.
        try FileManager.default.removeItem(at: file)
        var text = try line(jobs)
        try check(text.hasPrefix("The job reported it failed at ") && text.hasSuffix("\nThe file is no longer there."), text)
        jobs.end()
        try check(!jobs.report(.finished), "a report after Stop")
        jobs.share(label: "", file: file, hours: 1, window: nil)
        for (kind, start) in [(SharedJobStatus.Report.failed, "The job reported it failed at "), (.finished, "The job reported it finished at ")] {
            try check(jobs.report(kind), "report without a file")
            text = try line(jobs)
            try check(text.hasPrefix(start) && text.hasSuffix("\nNo file yet."), text)
        }
        jobs.end()
    }

    static func reason(_ result: Result<URL, FileRefusal>?) -> FileRefusal? {
        if case .failure(let reason)? = result { reason } else { nil }
    }

    static func refusals() throws {
        let (jobs, fetch) = feature()
        try check(!jobs.share(label: "x", file: root.appendingPathComponent("missing/out.txt"), hours: 1, window: nil), "missing folder")
        let file = root.appendingPathComponent("out.txt")
        try write(Data("one".utf8), file)
        jobs.share(label: "x", file: file, hours: 1, window: nil)
        guard let id = jobs.job?.id else { throw Failure(description: "no job") }
        try check(try fetch.sharedFile?(id).get().lastPathComponent == "out.txt", "shared file")
        try check(reason(fetch.sharedFile?(UUID())) == .ended, "another ID")
        // A rename over the file is how many tools write. That stays allowed.
        let next = root.appendingPathComponent("next.txt")
        try write(Data("two".utf8), next)
        rename(next.path, file.path)
        try check(try Data(contentsOf: fetch.sharedFile!(id).get()) == Data("two".utf8), "atomic replacement")
        let secret = root.appendingPathComponent("secret.txt")
        try write(Data("secret".utf8), secret)
        try FileManager.default.removeItem(at: file)
        try check(reason(fetch.sharedFile?(id)) == .missing, "removed file")
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: secret)
        try check(reason(fetch.sharedFile?(id)) == .unsupported && jobs.job?.status(now: clock).file == .refused, "link")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        try check(reason(fetch.sharedFile?(id)) == .unsupported, "folder in place of the file")
        try FileManager.default.removeItem(at: file)
        clock += 3_601
        try check(reason(fetch.sharedFile?(id)) == .ended && jobs.job == nil, "expired")
        try write(Data("three".utf8), file)
        jobs.share(label: "x", file: file, hours: 1, window: nil)
        let second = jobs.job?.id
        jobs.share(label: "y", file: secret, hours: 1, window: nil)
        try check(second != nil && reason(fetch.sharedFile?(second!)) == .ended, "a second job kept the first")
        let last = jobs.job?.id
        jobs.end()
        try check(reason(fetch.sharedFile?(last!)) == .ended, "after Stop")
    }

    /// Sends the job's file through the real outbox and fetcher. Tests/CompanionFiles.swift
    /// ends a job in the middle of a transfer, over the real link.
    static func fetch(_ jobs: SharedJobFeature, _ files: FileFetchFeature) async throws -> FileFetcher {
        let outbox = FileOutbox()
        let folder = root.appendingPathComponent("copies-\(UUID().uuidString)")
        let fetcher = FileFetcher(folder: folder)
        var queue: [FileFetchRequest] = []
        fetcher.send = { queue.append($0); return true }
        guard let id = jobs.job?.id else { throw Failure(description: "no job") }
        fetcher.ask { true }
        fetcher.receive(try JSONEncoder().encode(FileFetchReply.offer(try await outbox.offer(try files.sharedFile!(id).get()).get())))
        fetcher.confirm()
        while !queue.isEmpty {
            var replies: [FileFetchReply] = []
            switch queue.removeFirst() {
            case .confirm(let offer): replies = await outbox.begin(offer, current: try files.sharedFile!(id).get())
            case .ack(let offer, let offset): replies = await outbox.acknowledge(offer, offset)
            default: break
            }
            for reply in replies { fetcher.receive(try JSONEncoder().encode(reply)) }
        }
        return fetcher
    }

    static func originals() async throws {
        let (jobs, files) = feature()
        let pdf = NSMutableData()
        var page = CGRect(x: 0, y: 0, width: 300, height: 200)
        guard let consumer = CGDataConsumer(data: pdf), let context = CGContext(consumer: consumer, mediaBox: &page, nil) else {
            throw Failure(description: "PDF")
        }
        for _ in 0..<3 { context.beginPDFPage(nil); context.fill(CGRect(x: 20, y: 20, width: 90, height: 40)); context.endPDFPage() }
        context.closePDF()
        // The transfer never reads the format, so a file with a QuickTime header stands in for a video.
        let movie = Data([0, 0, 0, 20]) + Data("ftypqt  ".utf8) + Data((0..<900_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let log = Data((0..<20_000).map { "step \($0)\n" }.joined().utf8)
        for (name, data) in [("report.pdf", pdf as Data), ("job.log", log), ("clip.mov", movie)] {
            let url = root.appendingPathComponent(name)
            try write(data, url)
            jobs.share(label: name, file: url, hours: 8, window: nil)
            let fetcher = try await fetch(jobs, files)
            guard case .ready(_, let copy) = fetcher.phase else { throw Failure(description: "\(name): \(fetcher.phase)") }
            try check(FileTransfer.digest(try Data(contentsOf: copy)) == FileTransfer.digest(data), "\(name) differs")
            fetcher.close()
        }
    }

    static func expiry() async throws {
        let (jobs, _) = feature()
        let url = root.appendingPathComponent("long.bin")
        try write(Data("x".utf8), url)
        // The Mac ends it on its own, without a request from the phone.
        jobs.share(label: "long", file: url, hours: 1, window: nil)
        clock += 3_601
        for _ in 0..<500 where jobs.job != nil { try await Task.sleep(for: .milliseconds(10)) }
        try check(jobs.job == nil, "the timer did not end the job")
    }
}
