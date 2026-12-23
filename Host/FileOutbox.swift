// Sends one reviewed file to the paired viewer, read-only and never by path.
import CryptoKit
import Darwin
import Foundation
import UniformTypeIdentifiers

/// Everything that changes when a file is edited, replaced or truncated.
struct FileIdentity: Codable, Equatable, Sendable {
    let device: Int32
    let inode: UInt64
    let size: Int64
    private let modifiedSeconds, modifiedNanoseconds, changedSeconds, changedNanoseconds: Int

    init(_ info: stat) {
        (device, inode, size) = (info.st_dev, info.st_ino, info.st_size)
        (modifiedSeconds, modifiedNanoseconds) = (info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec)
        (changedSeconds, changedNanoseconds) = (info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec)
    }

    var modified: Date {
        Date(timeIntervalSince1970: Double(modifiedSeconds) + Double(modifiedNanoseconds) / 1e9)
    }

    /// Ignores attribute changes, which update the change time but not the contents.
    func sameContent(as other: Self) -> Bool {
        inode == other.inode && size == other.size && modifiedSeconds == other.modifiedSeconds
            && modifiedNanoseconds == other.modifiedNanoseconds
    }

    static func current(_ path: String) -> Self? {
        var info = stat()
        return lstat(path, &info) == 0 ? Self(info) : nil
    }
}

actor FileOutbox {
    private struct Offer {
        let id: UUID
        let url: URL
        let identity: FileIdentity
        let expires: Date
    }

    private struct Outgoing {
        let id: UUID
        let path: String
        let identity: FileIdentity
        let file: Int32
        var window: FileSendWindow
        var hash = SHA256()
    }

    static let lifetime: TimeInterval = 60

    private let now: @Sendable () -> Date
    private var offered: Offer?
    private var outgoing: Outgoing?

    init(now: @escaping @Sendable () -> Date = { Date() }) { self.now = now }

    var busy: Bool { outgoing != nil }
    var sending: UUID? { outgoing?.id }

    /// Metadata only. The file's contents are not opened until the viewer confirms.
    func offer(_ url: URL) -> Result<FileOffer, FileRefusal> {
        guard outgoing == nil else { return .failure(.busy) }
        offered = nil
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return .failure(.missing) }
        if let refusal = Self.refusal(mode: info.st_mode, flags: info.st_flags, size: info.st_size) {
            return .failure(refusal)
        }
        guard !Self.isAlias(url.path) else { return .failure(.unsupported) }
        let identity = FileIdentity(info)
        let offer = Offer(id: UUID(), url: url, identity: identity, expires: now().addingTimeInterval(Self.lifetime))
        offered = offer
        let type = UTType(filenameExtension: url.pathExtension) ?? .data
        return .success(FileOffer(id: offer.id, name: url.lastPathComponent, type: type.identifier,
                                  size: identity.size, modified: identity.modified, lifetime: Self.lifetime))
    }

    /// `current` is what is selected or shared right now, read again after the confirmation.
    func begin(_ id: UUID, current: URL) -> [FileFetchReply] {
        guard outgoing == nil else { return [.aborted(id: id, reason: .busy)] }
        guard let offer = offered, offer.id == id else { return [.aborted(id: id, reason: .expired)] }
        offered = nil
        guard now() < offer.expires else { return [.aborted(id: id, reason: .expired)] }
        guard current.path == offer.url.path else { return [.aborted(id: id, reason: .selectionChanged)] }
        guard FileIdentity.current(current.path) == offer.identity else { return [.aborted(id: id, reason: .changed)] }
        let file = open(current.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return [.aborted(id: id, reason: .unreadable)] }
        outgoing = Outgoing(id: id, path: current.path, identity: offer.identity, file: file,
                            window: FileSendWindow(size: offer.identity.size))
        return send()
    }

    func acknowledge(_ id: UUID, _ offset: Int64) -> [FileFetchReply] {
        guard outgoing?.id == id else { return [] }
        guard outgoing?.window.acknowledge(offset) == true else { return abort(.stopped) }
        return send()
    }

    /// Ends the transfer or withdraws the offer. The viewer drops its partial copy.
    func abort(_ reason: FileRefusal) -> [FileFetchReply] {
        if let current = outgoing {
            close(current.file)
            outgoing = nil
            return [.aborted(id: current.id, reason: reason)]
        }
        guard let offer = offered else { return [] }
        offered = nil
        return [.aborted(id: offer.id, reason: reason)]
    }

    /// A file that was sent meanwhile, and the next offer, are not what the owner stopped.
    func stop(_ id: UUID) -> [FileFetchReply] { outgoing?.id == id ? abort(.stopped) : [] }

    func cancel(_ id: UUID) {
        if outgoing?.id == id || offered?.id == id { _ = abort(.stopped) }
    }

    private func send() -> [FileFetchReply] {
        var replies: [FileFetchReply] = []
        while let range = outgoing?.window.next(), let current = outgoing {
            // Check before and after reading, by descriptor and by path, so an
            // edit, a truncation and a rename over the file are all caught.
            guard unchanged(current), let bytes = Self.read(current.file, range), unchanged(current) else {
                return replies + abort(.changed)
            }
            outgoing?.hash.update(data: bytes)
            replies.append(.chunk(id: current.id, offset: range.lowerBound, bytes: bytes))
        }
        guard let current = outgoing, current.window.complete else { return replies }
        guard unchanged(current) else { return replies + abort(.changed) }
        close(current.file)
        outgoing = nil
        return replies + [.finish(id: current.id, sha256: Data(current.hash.finalize()))]
    }

    private func unchanged(_ current: Outgoing) -> Bool {
        var info = stat()
        return fstat(current.file, &info) == 0 && FileIdentity(info) == current.identity
            && FileIdentity.current(current.path) == current.identity
    }

    static func refusal(mode: mode_t, flags: UInt32, size: Int64) -> FileRefusal? {
        guard mode & S_IFMT == S_IFREG else { return .unsupported }
        // Reading a dataless file would start an iCloud download the owner didn't ask for.
        if flags & UInt32(SF_DATALESS) != 0 { return .notDownloaded }
        return size > FileTransfer.fetchLimit ? .tooLarge : nil
    }

    /// Finder marks alias files in the flags field of FinderInfo.
    private static func isAlias(_ path: String) -> Bool {
        var info = [UInt8](repeating: 0, count: 32)
        let count = getxattr(path, "com.apple.FinderInfo", &info, info.count, 0, XATTR_NOFOLLOW)
        return count >= 10 && info[8] & 0x80 != 0
    }

    private static func read(_ fd: Int32, _ range: Range<Int64>) -> Data? {
        let size = Int(range.upperBound - range.lowerBound)
        var data = Data(count: size)
        let count = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, size, range.lowerBound) }
        return count == size ? data : nil
    }
}

/// Where a requested file comes from. The source is asked twice: when the
/// viewer asks, and again when it confirms.
@MainActor
protocol FileSelectionSource: AnyObject {
    /// Never shows a permission prompt unless `asking` is true.
    func allowed(asking: Bool) async -> Bool
    func selected() async -> Result<URL, FileRefusal>
}

@MainActor
final class FileFetchFeature: ObservableObject, HostFeature {
    static let name = "file-fetch"
    private static let enabledKey = "host.fileFetch.finder.v1"

    private enum Event: Sendable {
        case request(FileFetchRequest, HostFeatureReply)
        /// A file the owner already shared, such as a job's output.
        case shared(owner: UUID, HostFeatureReply)
        case withdraw(owner: UUID?, FileRefusal)
        case stop(UUID)
        case leave(FileRefusal)
    }

    /// The owner's separate permission to answer requests for Finder's selection.
    @Published private(set) var finderAllowed: Bool
    @Published private(set) var askingPermission = false
    @Published private(set) var note: String?
    /// The transfer whose bytes are leaving. An offer only names a file.
    @Published private(set) var sending: UUID?

    /// Checks a shared file again and returns it only while sharing is still on.
    var sharedFile: ((UUID) -> Result<URL, FileRefusal>)?

    private let finder: any FileSelectionSource
    private let defaults: UserDefaults
    private let outbox: FileOutbox
    private let events: AsyncStream<Event>.Continuation
    private var attachment: HostFeatureReply?
    /// The attachment, once the viewer has shown that it knows this feature.
    private var reply: HostFeatureReply?
    /// Nil for a Finder request, otherwise the job that owns the current offer.
    private var owner: UUID?
    private var queued = 0

    init(finder: any FileSelectionSource, defaults: UserDefaults = .standard, outbox: FileOutbox = FileOutbox()) {
        self.finder = finder
        self.defaults = defaults
        self.outbox = outbox
        finderAllowed = defaults.bool(forKey: Self.enabledKey)
        let (stream, continuation) = AsyncStream<Event>.makeStream()
        events = continuation
        Task { [weak self] in
            for await event in stream {
                await self?.process(event)
                await self?.follow()
            }
        }
    }

    deinit { events.finish() }

    /// The only place that may bring up macOS's Automation prompt.
    func allowFinder(_ on: Bool) {
        note = nil
        guard on else {
            askingPermission = false
            setFinder(false)
            return
        }
        guard !askingPermission else { return }
        askingPermission = true
        Task {
            let granted = await finder.allowed(asking: true)
            // Withdrawn while macOS was asking, with the pairing it was for.
            guard askingPermission else { return }
            askingPermission = false
            setFinder(granted)
            if !granted {
                note = String(localized: "Allow FastPort Host to control Finder in System Settings ▸ Privacy & Security ▸ Automation.")
            }
        }
    }

    private func setFinder(_ on: Bool) {
        finderAllowed = on
        defaults.set(on, forKey: Self.enabledKey)
        if !on { events.yield(.withdraw(owner: nil, .off)) }
        reply?.send(FileFetchReply.available(finder: on))
    }

    func offerShared(owner: UUID) {
        if let reply { events.yield(.shared(owner: owner, reply)) }
    }

    func withdrawShared(owner: UUID) { events.yield(.withdraw(owner: owner, .ended)) }

    func attached(_ reply: HostFeatureReply) {
        attachment = reply
    }

    func receive(_ payload: Data) {
        guard let reply = attachment, queued < 32,
              let request = try? JSONDecoder().decode(FileFetchRequest.self, from: payload) else { return }
        self.reply = reply
        queued += 1
        events.yield(.request(request, reply))
    }

    func detached() {
        (attachment, reply) = (nil, nil)
        events.yield(.leave(.disconnected))
    }

    /// The viewer's acknowledgements are refused from here on.
    func controlBlocked() { events.yield(.leave(.blocked)) }

    func pairingEnded() { allowFinder(false) }

    /// From the Mac's menu. Ends this file, keeps the permissions and tells the viewer.
    func stopTransfer() {
        if let sending { events.yield(.stop(sending)) }
    }

    private func follow() async {
        let current = await outbox.sending
        if current != sending { sending = current }
    }

    private func process(_ event: Event) async {
        switch event {
        case .request(let request, let reply):
            await answer(request, reply)
            queued -= 1
        case .shared(let owner, let reply):
            guard let result = sharedFile?(owner) else { return }
            await offer(result, owner: owner, reply)
        case .withdraw(let owner, let reason):
            guard self.owner == owner else { return }
            send(await outbox.abort(reason), to: reply)
        case .stop(let id):
            send(await outbox.stop(id), to: reply)
        case .leave(let reason):
            send(await outbox.abort(reason), to: reply)
        }
    }

    private func answer(_ request: FileFetchRequest, _ reply: HostFeatureReply) async {
        switch request {
        case .hello: reply.send(FileFetchReply.available(finder: finderAllowed))
        case .request:
            guard await !outbox.busy else { reply.send(FileFetchReply.refused(.busy)); return }
            await offer(await selection(), owner: nil, reply)
        case .confirm(let id):
            let current: Result<URL, FileRefusal>
            if let owner { current = sharedFile?(owner) ?? .failure(.ended) } else { current = await selection() }
            switch current {
            case .success(let url): send(await outbox.begin(id, current: url), to: reply)
            case .failure(let reason):
                await outbox.cancel(id)
                // Nothing or something else selected now is a change, not a new instruction.
                let changed = reason == .nothingSelected || reason == .severalSelected
                reply.send(FileFetchReply.aborted(id: id, reason: changed ? .selectionChanged : reason))
            }
        case .ack(let id, let offset): send(await outbox.acknowledge(id, offset), to: reply)
        case .cancel(let id): await outbox.cancel(id)
        }
    }

    private func selection() async -> Result<URL, FileRefusal> {
        guard finderAllowed else { return .failure(.off) }
        guard await finder.allowed(asking: false) else { return .failure(.permission) }
        return await finder.selected()
    }

    private func offer(_ file: Result<URL, FileRefusal>, owner: UUID?, _ reply: HostFeatureReply) async {
        switch file {
        case .failure(let reason): reply.send(FileFetchReply.refused(reason))
        case .success(let url):
            switch await outbox.offer(url) {
            case .success(let offer):
                self.owner = owner
                reply.send(FileFetchReply.offer(offer))
            case .failure(let reason): reply.send(FileFetchReply.refused(reason))
            }
        }
    }

    private func send(_ replies: [FileFetchReply], to reply: HostFeatureReply?) {
        for value in replies { reply?.send(value) }
    }
}
