
// Appended to CompanionSessionTests by Scripts/test-companion-session.sh. The
// real file features and the real phone side, over the same loopback TLS link.
import ApplicationServices

private final class ChosenFile: FileSelectionSource {
    var url: URL?
    func allowed(asking: Bool) async -> Bool { true }
    func selected() async -> Result<URL, FileRefusal> { url.map { .success($0) } ?? .failure(.nothingSelected) }
}

@MainActor
private final class RecordedWindows: JobWindowSource {
    var allowed = true
    var open = true
    var shown: [String] = []
    func windows() -> [JobWindow] { [] }
    func show(_ window: JobWindow) -> Bool {
        if open { shown.append(window.title) }
        return open
    }
}

@MainActor
private enum FileFixtures {
    static let root = FileManager.default.temporaryDirectory.appendingPathComponent("files-\(UUID().uuidString)")
    /// A path keeps the values in the temporary folder, out of this Mac's preferences.
    static let defaults = UserDefaults(suiteName: root.appendingPathComponent("defaults").path)!
    static let finder = ChosenFile()
    static let windows = RecordedWindows()
    static var skew: TimeInterval = 0
    static let mac = HostFileTransfers(defaults: defaults, journal: root.appendingPathComponent("journal.json"),
                                       finder: finder, windows: windows, now: { Date() + skew })
    /// Another run of this test on the same Mac clears the default folder.
    static let copies = root.appendingPathComponent("files-from-mac", isDirectory: true)
    static let phone = MacFiles(defaults: defaults, fetcher: FileFetcher(folder: copies))
    static let inbox = root.appendingPathComponent("Inbox", isDirectory: true)

    static func data(_ count: Int, _ seed: UInt32) -> Data {
        var state = seed | 1
        return Data((0..<count / 4).flatMap { _ -> [UInt8] in
            state ^= state << 13; state ^= state >> 17; state ^= state << 5
            return withUnsafeBytes(of: state) { Array($0) }
        })
    }

    static func saved() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: inbox.path)) ?? []).sorted() }
}

private extension CompanionSessionTests {
    var saver: FileSaver { FileFixtures.phone.saver }
    var fetcher: FileFetcher { FileFixtures.phone.fetcher }
    var partialCopies: Bool { FileManager.default.fileExists(atPath: FileFixtures.copies.path) }

    func installFiles() throws {
        try FileManager.default.createDirectory(at: FileFixtures.inbox, withIntermediateDirectories: true)
        FileFixtures.mac.install(on: host)
    }

    /// A viewer from before feature packets closes the link when it gets one.
    func olderFileViewer() async throws {
        var packets = 0
        for name in [FileSaver.feature, FileFetcher.feature, SharedJobModel.feature] {
            viewer.onFeature(name) { if $0 != nil { packets += 1 } }
        }
        FileFixtures.mac.inbox.choose(ApprovedFolder(FileFixtures.inbox))
        FileFixtures.mac.fetch.allowFinder(true)
        FileFixtures.mac.jobs.share(label: "x", file: FileFixtures.root.appendingPathComponent("x"), hours: 1, window: nil)
        viewer.pause()
        try await wait("paused older viewer") { !host.connected }
        try await attach()
        // Longer than the job's own refresh interval.
        try await Task.sleep(for: .milliseconds(2_500))
        try check(packets == 0 && viewer.ready, "the Mac sent \(packets) feature packets before the viewer asked")
        FileFixtures.mac.inbox.choose(nil)
        FileFixtures.mac.fetch.allowFinder(false)
        FileFixtures.mac.jobs.end()
        FileFixtures.phone.connect(viewer, key: "test-mac")
    }

    func files() async throws {
        try await olderFileViewer()
        try await saveWithAudio()
        try await heldUp()
        try await saveInterrupted()
        try await saveBlocked()
        try await fetchInterrupted()
        try await sharedJobEnds()
        try await sharedJob()
        UIAccessibility.announcements = []
    }

    func reconnect() async throws {
        try await wait("reconnected", timeout: .seconds(20)) { viewer.ready && host.connected }
    }

    /// A busy Mac can hold this process up for longer than the link waits for
    /// its peer. That closed the link during a save, though nobody had left.
    func heldUp() async throws {
        let peer = host.peer
        usleep(9_000_000)
        try await Task.sleep(for: .seconds(3))
        try check(peer != nil && host.peer === peer && viewer.ready, "a stall of our own closed the link")
    }

    func saveWithAudio() async throws {
        let small = Data("hello".utf8)
        try check(saver.folder == nil && !FileFixtures.phone.canFetch, "file features must start off")
        saver.save([(UUID(), "a.txt", small)])
        try check(saver.entries.isEmpty, "saved without a folder")
        FileFixtures.mac.inbox.choose(ApprovedFolder(FileFixtures.inbox))
        try await wait("folder offer") { saver.folder == "Inbox" && saver.usable }

        // 10 MiB while Mac audio plays at its real rate.
        let played = viewer.device.received
        viewer.setListening(true, quiet: false)
        try await wait("audio") { viewer.status.listening && host.source.emit != nil }
        let audio = Task { @MainActor in
            while !Task.isCancelled {
                host.source.emit?(Data(count: 4_800))
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        defer { audio.cancel() }
        let peer = host.peer
        let large = FileFixtures.data(10 * 1024 * 1024, 7)
        let began = ContinuousClock.now
        saver.save([(UUID(), "../Large.bin", large), (UUID(), "a.txt", small)])
        var count = viewer.device.received.count
        var heard = ContinuousClock.now
        var gap = Duration.zero
        try await wait("10 MiB save", timeout: .seconds(120)) {
            if viewer.device.received.count != count {
                gap = max(gap, heard.duration(to: .now))
                (count, heard) = (viewer.device.received.count, .now)
            }
            return saver.entries.count == 2 && !saver.busy
        }
        try check(saver.entries.map(\.state) == [.saved(name: "Large.bin"), .saved(name: "a.txt")], "\(saver.entries.map(\.state))")
        try check(try FileTransfer.digest(Data(contentsOf: FileFixtures.inbox.appendingPathComponent("Large.bin"))) ==
                  FileTransfer.digest(large), "large file differs")
        try check(peer != nil && host.peer === peer && viewer.ready, "the transfer closed the link")
        try check(count - played.count >= 3 && gap < .seconds(8), "audio starved: \(count - played.count) packets, gap \(gap)")
        print("10 MiB with audio: \(began.duration(to: .now)), \(count - played.count) audio packets, longest gap \(gap)")
        audio.cancel()
        viewer.setListening(false, quiet: false)
        try await wait("audio off") { !viewer.status.listening && host.source.emit == nil }
        viewer.device.received = played
        for entry in saver.entries { saver.dismiss(entry.id) }

        // A viewer that ignores acknowledgements loses the transfer, not the link.
        let id = UUID()
        let flood = FileFixtures.data(40 * FileTransfer.chunk, 3)
        var refused = false
        viewer.onFeature(FileSaver.feature) { payload in
            guard let payload, let reply = try? JSONDecoder().decode(FileSaveReply.self, from: payload) else { return }
            if case .receipt(id, .notSaved, _, _) = reply { refused = true }
        }
        viewer.send(FileSaveRequest.offer(id: id, name: "flood", size: Int64(flood.count), sha256: FileTransfer.digest(flood)), to: FileSaver.feature)
        for index in 0..<20 {
            let start = index * FileTransfer.chunk
            viewer.send(FileSaveRequest.chunk(id: id, offset: Int64(start), bytes: flood.subdata(in: start..<start + FileTransfer.chunk)),
                        to: FileSaver.feature)
        }
        viewer.send(FileSaveRequest.cancel(id: id), to: FileSaver.feature)
        try await wait("flood refused") { refused && FileFixtures.saved() == ["Large.bin", "a.txt"] }
        FileFixtures.phone.connect(viewer, key: "test-mac")
        try check(viewer.ready && host.peer === peer, "flood closed the link")
    }

    /// The Mac's owner switches on View only in the middle of a save.
    func saveBlocked() async throws {
        let forward = saver.send
        defer { saver.send = forward }
        var chunks = 0
        saver.send = { [engine] request in
            if case .chunk = request {
                chunks += 1
                if chunks == 3 { engine.viewOnly = true }
            }
            return forward?(request) ?? false
        }
        saver.save([(UUID(), "Blocked.bin", FileFixtures.data(FileTransfer.chunk * 100, 9)),
                    (UUID(), "Next.txt", Data("next".utf8))])
        try await wait("blocked save") { !saver.busy && viewer.viewOnly }
        try check(saver.entries.suffix(2).allSatisfy { $0.state == .failed(.blocked) }, "\(saver.entries.map(\.state))")
        try await wait("partial file removed after the block") { !FileFixtures.saved().contains { $0.hasSuffix(".part") } }
        try check(!FileFixtures.saved().contains("Blocked.bin"), "a blocked save was published")
        try await wait("file requests hidden") { FileFixtures.phone.blocked }
        try check(FileFixtures.phone.request == nil, "offered a file request the Mac refuses")
        saver.send = forward

        // A viewer that attaches while blocked has to be recognized afterwards.
        viewer.pause()
        try await wait("pause while blocked") { !host.connected }
        try await attach()
        try await wait("blocked after attaching") { viewer.viewOnly }
        engine.viewOnly = false
        try await wait("files after the block") { !FileFixtures.phone.blocked && saver.usable }
        saver.save([(UUID(), "After.txt", Data("after".utf8))])
        try await wait("save after the block") { saver.entries.last?.state == .saved(name: "After.txt") }
        try FileManager.default.removeItem(at: FileFixtures.inbox.appendingPathComponent("After.txt"))
        for entry in saver.entries { saver.dismiss(entry.id) }
    }

    func saveInterrupted() async throws {
        let companion = viewer
        let forward = saver.send
        defer { saver.send = forward }
        let size = FileTransfer.chunk * 100
        for percent in [0, 50, 99] {
            let limit = Int64(size * percent / 100)
            saver.send = { request in
                if case .chunk(_, let offset, _) = request, offset >= limit { companion.channel?.close(); return true }
                return forward?(request) ?? false
            }
            saver.save([(UUID(), "Cut.bin", FileFixtures.data(size, UInt32(percent + 1)))])
            try await wait("interrupted save", timeout: .seconds(30)) { !saver.busy }
            try check(saver.entries.last?.state == .failed(.disconnected), "\(percent)%: \(String(describing: saver.entries.last?.state))")
            saver.send = forward
            try await wait("partial file removed") { !FileFixtures.saved().contains { $0.hasSuffix(".part") } }
            try check(!FileFixtures.saved().contains("Cut.bin"), "interrupted file published at \(percent)%")
            try await reconnect()
            try await wait("folder after reconnect") { saver.usable }
        }
        // The answer is lost. The phone may not guess, and the Mac must know.
        let contents = FileFixtures.data(size, 200)
        let item = UUID()
        saver.send = { request in
            let sent = forward?(request) ?? false
            if case .finish = request {
                // Drop the link when the receipt arrives, as if it never did.
                companion.onFeature(FileSaver.feature) { payload in
                    guard let payload, let reply = try? JSONDecoder().decode(FileSaveReply.self, from: payload),
                          case .receipt = reply else { FileFixtures.phone.saver.receive(payload); return }
                    FileFixtures.phone.connect(companion, key: "test-mac")
                    companion.channel?.close()
                }
            }
            return sent
        }
        saver.save([(item, "Lost.bin", contents)])
        try await wait("unknown result") { saver.entries.last?.state == .unknown }
        guard let unknown = saver.entries.last else { throw Failure(description: "no entry") }
        try check(!saver.canSave(item), "an unknown file could be sent again without a check")
        try await reconnect()
        try await wait("folder after the lost receipt") { saver.usable }
        saver.check(unknown.id)
        try await wait("checked result") { saver.entries.last?.state == .saved(name: "Lost.bin") }

        // Same contents staged again after a relaunch: checked by hash, not sent twice.
        let relaunched = FileSaver(defaults: FileFixtures.defaults)
        FileFixtures.defaults.set(try JSONEncoder().encode([unknown]), forKey: "viewer.unknownSaves.v1")
        relaunched.open(mac: "test-mac")
        try check(relaunched.visible.map(\.name) == ["Lost.bin"] && relaunched.visible.first?.state == .unknown &&
                  !relaunched.canRetry(unknown), "unknown result after a relaunch")
        relaunched.open(mac: "another-mac")
        try check(relaunched.visible.isEmpty, "an unknown result moved to another Mac")
        relaunched.open(mac: "test-mac")
        relaunched.send = forward
        companion.onFeature(FileSaver.feature) { relaunched.receive($0) }
        relaunched.receive(try JSONEncoder().encode(FileSaveReply.folder(name: "Inbox", usable: true)))
        relaunched.save([(UUID(), "Lost.bin", contents)])
        try await wait("hash check before a retry") { relaunched.visible.last?.state == .saved(name: "Lost.bin") }
        FileFixtures.phone.connect(viewer, key: "test-mac")
        try check(FileFixtures.saved() == ["Large.bin", "Lost.bin", "a.txt"], "duplicate or missing: \(FileFixtures.saved())")
        try check(FileFixtures.defaults.data(forKey: "viewer.unknownSaves.v1") == nil, "settled result still remembered")
        for entry in saver.entries { saver.dismiss(entry.id) }
        try check(saver.entries.isEmpty, "rows left")
    }

    func fetchInterrupted() async throws {
        let source = FileFixtures.root.appendingPathComponent("Result.pdf")
        let contents = FileFixtures.data(FileTransfer.chunk * 100, 5)
        try contents.write(to: source)
        FileFixtures.finder.url = source
        try check(viewer.send(FileFetchRequest.request, to: FileFetcher.feature), "request")
        fetcher.askForSelection()
        try await wait("refused while off") { fetcher.phase == .failed(.off) }
        FileFixtures.mac.fetch.allowFinder(true)
        try await wait("request allowed") { FileFixtures.phone.canFetch }
        FileFixtures.finder.url = nil
        fetcher.askForSelection()
        try await wait("empty selection") { fetcher.phase == .failed(.nothingSelected) }
        FileFixtures.finder.url = source

        func review() async throws {
            fetcher.askForSelection()
            try await wait("offer") { if case .review = fetcher.phase { true } else { false } }
        }
        try await review()
        try check(!partialCopies, "a copy before the confirmation")
        FileFixtures.finder.url = FileFixtures.inbox.appendingPathComponent("a.txt")
        fetcher.confirm()
        try await wait("changed selection") { fetcher.phase == .failed(.selectionChanged) }
        FileFixtures.finder.url = source

        let companion = viewer
        let forward = fetcher.send
        for percent in [0, 50, 99] {
            let limit = Int64(contents.count * percent / 100)
            fetcher.send = { request in
                if case .ack(_, let offset) = request, offset >= limit { companion.channel?.close(); return true }
                return forward?(request) ?? false
            }
            try await review()
            fetcher.confirm()
            try await wait("lost link at \(percent)%", timeout: .seconds(20)) { fetcher.phase == .failed(.disconnected) }
            try check(!partialCopies, "partial copy left at \(percent)%")
            fetcher.send = forward
            try await reconnect()
            try await wait("offer channel") { FileFixtures.phone.canFetch }
        }
        try await review()
        fetcher.confirm()
        try await wait("fetched", timeout: .seconds(60)) { if case .ready = fetcher.phase { true } else { false } }
        guard case .ready(_, let copy) = fetcher.phase else { return }
        try check(copy.lastPathComponent == "Result.pdf" && (try Data(contentsOf: copy)) == contents, "copy differs")
        fetcher.close()
        try check(!partialCopies, "copy after closing")
        // View only ends the transfer, and says why.
        try await review()
        fetcher.confirm()
        engine.viewOnly = true
        try await wait("blocked fetch") { fetcher.phase == .failed(.blocked) }
        try check(!partialCopies, "partial copy after the block")
        engine.viewOnly = false
        try await wait("requests after the block") { !FileFixtures.phone.blocked && FileFixtures.phone.canFetch }
        // Turning the switch off in the middle stops the transfer.
        try await review()
        fetcher.confirm()
        FileFixtures.mac.fetch.allowFinder(false)
        try await wait("switch off") { fetcher.phase == .failed(.off) && !FileFixtures.phone.canFetch }
        try check(!partialCopies, "partial copy after the switch")
    }

    /// Access that ends in the middle of a transfer stops it, without the phone asking again.
    func sharedJobEnds() async throws {
        let model = FileFixtures.phone.job
        let jobs = FileFixtures.mac.jobs
        let output = FileFixtures.root.appendingPathComponent("long.bin")
        let size = FileTransfer.chunk * 100
        try FileFixtures.data(size, 9).write(to: output)
        let forward = fetcher.send
        defer { (fetcher.send, FileFixtures.skew) = (forward, 0) }
        for expires in [false, true] {
            jobs.share(label: "Long", file: output, hours: 1, window: nil)
            try await wait("long job") { model.job?.label == "Long" && model.job?.file == .ready }
            fetcher.ask(model.requestFile)
            try await wait("long offer") { if case .review = fetcher.phase { true } else { false } }
            var ended = false
            fetcher.send = { request in
                if case .ack(_, let offset) = request, offset >= Int64(size / 2) {
                    if !ended {
                        ended = true
                        if expires { FileFixtures.skew = 3_601 } else { jobs.end() }
                    }
                    // Hold the transfer while the Mac's own timer notices the limit.
                    if expires { return true }
                }
                return forward?(request) ?? false
            }
            fetcher.confirm()
            try await wait("transfer after the job ended", timeout: .seconds(20)) {
                switch fetcher.phase { case .failed, .ready: true; default: false }
            }
            try check(ended && fetcher.phase == .failed(.ended) && jobs.job == nil, "\(expires ? "expiry" : "Stop") at 50%: \(fetcher.phase)")
            try check(!partialCopies, "partial copy after the job ended")
            try await wait("ended on the phone") { model.job == nil }
            fetcher.close()
            (fetcher.send, FileFixtures.skew) = (forward, 0)
        }
        try check(viewer.ready, "ending a job closed the link")
    }

    func sharedJob() async throws {
        let model = FileFixtures.phone.job
        let jobs = FileFixtures.mac.jobs
        let output = FileFixtures.root.appendingPathComponent("render.log")
        let window = JobWindow(app: "Editor", title: "render.log", pid: getpid(), element: AXUIElementCreateApplication(getpid()))
        try check(model.job == nil && !jobs.report(.finished), "a job before sharing")
        jobs.share(label: "Nightly", file: output, hours: 1, window: window)
        try await wait("job") { model.job?.label == "Nightly" && model.job?.hasWindow == true }
        try check(model.line(at: Date()) == "No file yet.", "status before the file exists")
        let contents = Data("frame 1\nframe 2\n".utf8)
        try contents.write(to: output)
        try await wait("file appeared") { model.job?.size == Int64(contents.count) }
        // Finder requests are off here. This file was approved on its own.
        fetcher.ask(model.requestFile)
        try await wait("job offer") { if case .review = fetcher.phase { true } else { false } }
        fetcher.confirm()
        try await wait("job file") { if case .ready = fetcher.phase { true } else { false } }
        if case .ready(let offer, let copy) = fetcher.phase {
            try check(try offer.name == "render.log" && Data(contentsOf: copy) == contents, "job copy differs")
        }
        fetcher.close()
        model.showWindow()
        try await wait("window shown") { model.windowShown }
        viewer.acceptsInput = { false }
        model.showWindow()
        try await Task.sleep(for: .milliseconds(200))
        viewer.acceptsInput = { true }
        try check(FileFixtures.windows.shown == ["render.log"], "raised a window for a viewer that may not act")
        FileFixtures.windows.open = false
        model.showWindow()
        try await wait("window closed") { model.windowClosed }
        try check(FileFixtures.windows.shown == ["render.log"], "another window was shown")
        viewer.send(SharedJobRequest.showWindow(id: UUID()), to: SharedJobModel.feature)
        viewer.send(SharedJobRequest.requestFile(id: UUID()), to: SharedJobModel.feature)
        try check(jobs.report(.finished), "report")
        try await wait("report") { model.job?.report == .finished }
        try check(FileFixtures.windows.shown == ["render.log"] && fetcher.phase == .idle, "an invented job ID worked")

        // A stream restart keeps the job. The phone forgets it until it is attached again.
        let id = jobs.job?.id
        viewer.pause()
        try await wait("paused") { !host.connected }
        try check(model.job == nil && jobs.job?.id == id, "job state while paused")
        try await attach()
        try await wait("job after the restart") { model.job?.id == id && id != nil }
    }

    /// A relaunch keeps what the owner allowed. A new key does not, even when
    /// the old one could not be read and so was never revoked.
    func filesAfterLockedLaunch() throws {
        let enabled = "host.companion.enabled.v1"
        MemoryDefaults.standard.set(true, forKey: enabled)
        defer {
            MemoryDefaults.standard.removeObject(forKey: enabled)
            _ = MemoryKey.remove(account: "host")
        }
        for locked in [false, true] {
            FileFixtures.mac.inbox.choose(ApprovedFolder(FileFixtures.inbox))
            FileFixtures.defaults.set(true, forKey: "host.fileFetch.finder.v1")
            if locked { _ = MemoryKey.remove(account: "host") } else { _ = MemoryKey.generate()?.save(account: "host") }
            let companion = HostCompanion(displays: VirtualDisplayManager())
            let files = HostFileTransfers(defaults: FileFixtures.defaults, journal: FileFixtures.root.appendingPathComponent("next.json"),
                                          finder: FileFixtures.finder, windows: FileFixtures.windows)
            files.install(on: companion)
            try check(companion.enabled == !locked && files.inbox.folder != nil && files.fetch.finderAllowed, "a relaunch lost the approvals")
            try check(companion.pairingCode(address: Loopback.address) != nil && companion.enabled, "pairing")
            try check((files.inbox.folder == nil) == locked && files.fetch.finderAllowed != locked,
                      locked ? "a new pairing inherited file access" : "showing the code again removed file access")
        }
    }

    /// After `terminate`, which revokes the pairing.
    func filesRevoked() throws {
        let mac = FileFixtures.mac
        try check(mac.jobs.job == nil && mac.inbox.folder == nil && !mac.fetch.finderAllowed, "file access survived a revoked pairing")
        try filesAfterLockedLaunch()
        try FileManager.default.removeItem(at: FileFixtures.root)
    }
}
