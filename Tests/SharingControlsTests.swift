// The real "Sharing now" model with the real file features, shared job and cover
// controller. The host, screens, Finder, windows and microphone driver are fakes,
// and files exist only in a temporary folder. No port, permission or setting is used.
import AppKit
import Combine
import CoreAudio
import Foundation

private struct Failure: Error, CustomStringConvertible { let description: String }

private func check(_ condition: Bool, _ message: String, line: Int = #line) throws {
    if !condition { throw Failure(description: "line \(line): \(message)") }
}

// MARK: - Stand-ins

/// The parts of the app's manager that the model reads.
@MainActor
final class HostManager: ObservableObject {
    final class Copies: ObservableObject {
        @Published private(set) var sharing = false
        func setSharing(_ value: Bool) { sharing = value }
    }
    @Published var isRunning = false
    @Published var viewers = EngineViewers()
    var engineStopped = true
    let virtualDisplay = VirtualDisplayManager(isEnabled: false, preset: .p1080, hiDPI: false, isSupported: false) { _, _ in
        throw VirtualDisplayError.unsupported
    }
    lazy var companion = HostCompanion(displays: virtualDisplay, output: MicrophoneOutput(hal: NoDriver()))
    let sharedText = Copies()
}

@MainActor
enum HostFeatures {
    static var screenCover: ScreenCoverController { fatalError("the test passes its own covers") }
}

private struct NoDriver: MicrophoneHAL {
    func microphone() -> AudioObjectID? { nil }
    func resolve(_ uid: String) -> AudioObjectID? { nil }
    func uid(of device: AudioObjectID) -> String? { nil }
    func alive(_ device: AudioObjectID) -> Bool { false }
    func defaultInput() -> AudioObjectID? { nil }
    func select(_ device: AudioObjectID) -> OSStatus { fatalError("changed the input") }
    func write(_ packet: Data, to device: AudioObjectID) -> OSStatus { fatalError("wrote to a driver") }
}

@MainActor
private final class Screens: ScreenCoverSystem {
    let screens = [CoverScreen(id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900)),
                   CoverScreen(id: 71, frame: CGRect(x: 0, y: 900, width: 1280, height: 800))]
    let canWatchKeys = true
    let keysArrive = true
    var covers: [UInt32] = []
    func isMirrored(_ display: UInt32) -> Bool { false }
    func watch(engine: Int32?, input: @escaping (Int64?) -> Void, interrupted: @escaping (ScreenCoverReason) -> Void,
               tick: @escaping @MainActor () -> Void) -> Bool { true }
    func stopWatching() {}
    func cover(_ screen: CoverScreen) -> Bool { covers.append(screen.id); return true }
    func explain(keys: Bool) {}
    func removeCovers() { covers = [] }
}

private final class Finder: FileSelectionSource {
    let url: URL
    init(_ url: URL) { self.url = url }
    func allowed(asking: Bool) async -> Bool { true }
    func selected() async -> Result<URL, FileRefusal> { .success(url) }
}

@MainActor
private final class Windows: JobWindowSource {
    let allowed = false
    func windows() -> [JobWindow] { [] }
    func show(_ window: JobWindow) -> Bool { false }
}

// MARK: - Test

@main @MainActor
private enum SharingControlsTests {
    static let root = FileManager.default.temporaryDirectory.appendingPathComponent("sharing-\(UUID().uuidString)")
    static let folder = root.appendingPathComponent("Inbox", isDirectory: true)
    static let source = root.appendingPathComponent("Result.bin")
    static let contents = Data(repeating: 7, count: FileTransfer.chunk * 4)

    static let manager = HostManager()
    static let screens = Screens()
    static let cover = ScreenCoverController(system: screens, allowed: true, save: { _ in })
    static let outbox = FileOutbox()
    // A path keeps the values in the temporary folder, out of this Mac's preferences.
    static let defaults = UserDefaults(suiteName: root.appendingPathComponent("defaults").path)!
    static let files = HostFileTransfers(defaults: defaults, journal: root.appendingPathComponent("journal.json"),
                                         finder: Finder(source), outbox: outbox, windows: Windows())
    static let sharing = HostSharing(manager: manager, files: files, cover: cover, defaults: defaults)

    static func main() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try contents.write(to: source)
        try await permissionsAreNotActivity()
        for order in [[SharingItem.cover, .fileToMac, .fileFromMac, .job], [.job, .fileFromMac, .fileToMac, .cover]] {
            try await eachStopEndsOne(order)
        }
        try await lateStop()
        try await lastSession()
        print("Sharing controls passed (files both ways, shared job, screen covers, each stop alone, last session)")
    }

    static func wait(_ message: String, line: Int = #line, until condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        try check(condition(), "timed out: \(message), \(sharing.state)", line: line)
    }

    static func rows(_ items: SharingItem...) -> [SharingState.Row] { [.screen, .unverified] + items.map { .item($0) } }
    static var partial: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".part") }
    }

    static func ask<Request: Encodable>(_ feature: any HostFeature, _ request: Request) throws {
        feature.receive(try JSONEncoder().encode(request))
    }

    static func attach() {
        files.inbox.attached(HostFeatureReply(name: FileInboxFeature.name, link: nil))
        files.fetch.attached(HostFeatureReply(name: FileFetchFeature.name, link: nil))
    }

    /// Offers a file and sends only its first part.
    @discardableResult
    static func upload(_ name: String) throws -> UUID {
        let id = UUID()
        try ask(files.inbox, FileSaveRequest.offer(id: id, name: name, size: Int64(contents.count), sha256: FileTransfer.digest(contents)))
        try ask(files.inbox, FileSaveRequest.chunk(id: id, offset: 0, bytes: contents.prefix(FileTransfer.chunk)))
        return id
    }

    static func share() throws {
        try check(files.jobs.share(label: "Build", file: root.appendingPathComponent("build.log"), hours: 1, window: nil), "job")
    }

    static func darken() throws {
        try check(cover.darken(display: 71, virtual: [], engine: nil) == nil && screens.covers == [1], "covers")
    }

    /// A folder, the Finder switch, an offer and an idle job without a stream share nothing yet.
    static func permissionsAreNotActivity() async throws {
        try check(sharing.state.rows.isEmpty, "rows at the start")
        try share()
        files.inbox.choose(ApprovedFolder(folder))
        files.fetch.allowFinder(true)
        try await wait("Finder switch") { files.fetch.finderAllowed && sharing.state.job }
        try check(sharing.state.rows.isEmpty, "a job nobody can reach is listed")
        files.jobs.end()

        manager.engineStopped = false
        manager.isRunning = true
        manager.viewers.apply(.connected(viewers: 1))
        attach()
        _ = try await outbox.offer(source).get()
        try ask(files.fetch, FileFetchRequest.hello)
        try await wait("stream") { sharing.state.rows == rows() }
        try await Task.sleep(for: .milliseconds(100))
        try check(sharing.state.rows == rows(), "an offer is not a transfer: \(sharing.state.rows)")
        _ = await outbox.abort(.stopped)
    }

    /// Everything at once, then one Stop after the other.
    static func eachStopEndsOne(_ order: [SharingItem]) async throws {
        try upload("Clip.mov")
        let offer = try await outbox.offer(source).get()
        try ask(files.fetch, FileFetchRequest.confirm(id: offer.id))
        try share()
        // The last Restore keeps a viewer from covering them again for 30 seconds.
        if cover.covered == 0, screens.covers.isEmpty, order.first == .cover { try darken() }
        var active: [SharingItem] = order.first == .cover ? [.cover, .fileToMac, .fileFromMac, .job] : [.fileToMac, .fileFromMac, .job]
        func expected() -> [SharingState.Row] { [.screen, .unverified] + active.map { .item($0) } }
        try await wait("all rows") { sharing.state.rows == expected() }
        try check(partial.count == 1, "no partial file: \(partial)")

        for item in order where active.contains(item) {
            sharing.stop(item)
            try check(sharing.stops.phase(item) == .stopping, "\(item) doesn't say it is stopping")
            active.removeAll { $0 == item }
            try await wait("\(item) ended alone") { sharing.state.rows == expected() }
            try check(sharing.stops.phase(item) == .none, "\(item) still says it is stopping")
            switch item {
            case .cover: try check(screens.covers.isEmpty && cover.darken(display: 71, virtual: [], engine: nil) == .wait, "covers came back")
            case .fileToMac: try check(partial.isEmpty && files.inbox.folder != nil, "partial file or folder")
            case .fileFromMac: try check(await !outbox.busy && files.fetch.finderAllowed, "outgoing file or its switch")
            default: try check(files.jobs.job == nil, "job")
            }
        }
        // It really was the last one, and the source is untouched.
        try check(try Data(contentsOf: source) == contents && manager.isRunning, "a stop reached too far")
    }

    /// A Stop that arrives after its file was saved must not end the next one.
    static func lateStop() async throws {
        let inbox = FileInbox(journal: root.appendingPathComponent("late.json"), folder: ApprovedFolder(folder))
        let (first, second) = (UUID(), UUID())
        let empty = FileTransfer.digest(Data())
        _ = await inbox.handle(.offer(id: first, name: "first", size: 0, sha256: empty))
        guard case .receipt(first, .saved, _, _)? = await inbox.handle(.finish(id: first)).last else { throw Failure(description: "first file") }
        _ = await inbox.handle(.offer(id: second, name: "second", size: 1, sha256: empty))
        let late = await inbox.stop(first)
        let still = await inbox.receiving
        try check(late.isEmpty && still == second, "a late stop ended the next file")
        try check(await inbox.stop(second) == [.receipt(id: second, state: .notSaved, name: nil, reason: .stopped)], "the viewer isn't told")
        try check(partial.isEmpty, "partial file")

        let offer = try await outbox.offer(source).get()
        try check(await outbox.stop(offer.id).isEmpty, "a stop withdrew an offer")
        _ = await outbox.begin(offer.id, current: source)
        let other = await outbox.stop(UUID())
        try check(await outbox.busy && other.isEmpty, "a late stop ended another file")
        try check(await outbox.stop(offer.id) == [.aborted(id: offer.id, reason: .stopped)], "the viewer isn't told")
    }

    static func lastSession() async throws {
        try upload("Last.mov")
        try await wait("last upload") { sharing.state.fileToMac }
        // Stream goes off: the link is gone, then the engine.
        manager.isRunning = false
        files.inbox.detached()
        files.fetch.detached()
        manager.viewers = EngineViewers()
        manager.engineStopped = true
        sharing.finish()
        try await wait("summary") { sharing.log.unchecked.isEmpty && sharing.log.last?.endedAt != nil }
        // Nobody was attached, so the job itself was never within reach.
        try check(sharing.log.last?.items == [.screen: .normal, .cover: .normal, .fileToMac: .normal, .fileFromMac: .normal],
                  "\(String(describing: sharing.log.last))")
        try check(sharing.state.rows.isEmpty && partial.isEmpty, "something is left")
        let saved = String(decoding: defaults.data(forKey: LastSharing.key) ?? Data(), as: UTF8.self)
        try check(!saved.isEmpty && !["Clip", "Last", "Result", "Build", "Inbox"].contains(where: saved.contains), saved)
    }
}
