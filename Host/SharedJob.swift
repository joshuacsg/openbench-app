// One output file, and optionally one window, that the Mac's owner shared for a while.
import AppKit
import ApplicationServices
import Foundation

// MARK: - Window

/// A window the owner picked. Accessibility gives windows no lasting ID, so a
/// window that was closed and opened again counts as closed.
struct JobWindow: Identifiable {
    let id = UUID()
    let app: String
    let title: String
    let pid: pid_t
    let element: AXUIElement
}

@MainActor
protocol JobWindowSource {
    var allowed: Bool { get }
    func windows() -> [JobWindow]
    /// Brings exactly this window forward, or returns false if it is gone.
    func show(_ window: JobWindow) -> Bool
}

struct AccessibilityWindows: JobWindowSource {
    var allowed: Bool { AXIsProcessTrusted() }

    func windows() -> [JobWindow] {
        guard allowed else { return [] }
        let own = ProcessInfo.processInfo.processIdentifier
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != own }
            .flatMap { app in
                elements(app.processIdentifier).compactMap { element -> JobWindow? in
                    let title = value(element, kAXTitleAttribute) as? String ?? ""
                    guard !title.isEmpty else { return nil }
                    return JobWindow(app: app.localizedName ?? "", title: title,
                                     pid: app.processIdentifier, element: element)
                }
            }
    }

    func show(_ window: JobWindow) -> Bool {
        guard allowed, let app = NSRunningApplication(processIdentifier: window.pid), !app.isTerminated,
              elements(window.pid).contains(where: { CFEqual($0, window.element) }) else { return false }
        if value(window.element, kAXMinimizedAttribute) as? Bool == true {
            AXUIElementSetAttributeValue(window.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        guard AXUIElementPerformAction(window.element, kAXRaiseAction as CFString) == .success else { return false }
        return app.activate()
    }

    private func elements(_ pid: pid_t) -> [AXUIElement] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        return value(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
    }

    private func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success ? result : nil
    }
}

// MARK: - Job

/// Held in memory only. It ends with its time limit, Stop, a revoked pairing or this app.
struct SharedJob {
    let id = UUID()
    let label: String
    let folder: ApprovedFolder
    let fileName: String
    let expires: Date
    let window: JobWindow?
    var report: (kind: SharedJobStatus.Report, at: Date, file: FileIdentity?)?
    /// The file existed at some point, so "no file yet" would be wrong.
    var seen = false

    var url: URL { folder.url.appendingPathComponent(fileName, isDirectory: false) }

    enum File { case none, refused, unavailable, ready(FileIdentity) }

    /// Tools often write a new file and rename it into place, so a different
    /// inode is fine. A link, folder or package at that name is not.
    func file() -> File {
        guard let fd = try? folder.open() else { return .unavailable }
        defer { close(fd) }
        var info = stat()
        guard fstatat(fd, fileName, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return .none }
        return info.st_mode & S_IFMT == S_IFREG ? .ready(FileIdentity(info)) : .refused
    }

    func status(now: Date) -> SharedJobStatus {
        var status = SharedJobStatus(id: id, label: label, fileName: fileName, file: .none,
                                     remaining: max(0, expires.timeIntervalSince(now)))
        status.hasWindow = window != nil
        status.report = report?.kind
        status.reportedAt = report?.at
        switch file() {
        case .none: status.file = seen || report?.file != nil ? .removed : .none
        case .refused: status.file = .refused
        case .unavailable: status.file = .unavailable
        case .ready(let identity):
            status.file = .ready
            status.size = identity.size
            status.modified = identity.modified
            status.quiet = max(0, now.timeIntervalSince(identity.modified))
            if let report { status.changedAfterReport = report.file?.sameContent(as: identity) != true }
        }
        return status
    }
}

@MainActor
final class SharedJobFeature: ObservableObject, HostFeature {
    static let name = "job-output"

    @Published private(set) var job: SharedJob?
    let windows: any JobWindowSource
    private let fetch: FileFetchFeature
    private let now: () -> Date
    private let interval: Duration
    private var attachment: HostFeatureReply?
    /// The attachment, once the viewer has shown that it knows this feature.
    private var reply: HostFeatureReply?
    private var last: SharedJobStatus?
    private var watching: Task<Void, Never>?
    private var expiry: Task<Void, Never>?

    init(fetch: FileFetchFeature, windows: any JobWindowSource,
         interval: Duration = .seconds(2), now: @escaping () -> Date = { Date() }) {
        (self.fetch, self.windows, self.interval, self.now) = (fetch, windows, interval, now)
        fetch.sharedFile = { [weak self] id in self?.shared(id) ?? .failure(.ended) }
    }

    /// The file may not exist yet. Its folder must.
    @discardableResult
    func share(label: String, file: URL, hours: Int, window: JobWindow?) -> Bool {
        let name = file.lastPathComponent
        guard let folder = ApprovedFolder(file.deletingLastPathComponent()), !name.isEmpty, name != "..", name != "." else { return false }
        end()
        let text = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let created = SharedJob(label: text.isEmpty ? name : String(text.prefix(80)), folder: folder, fileName: name,
                                expires: now().addingTimeInterval(Double(hours) * 3_600), window: window)
        job = created
        expiry = Task { [weak self] in
            // Sleep in steps: a sleeping Mac must not extend the access.
            while !Task.isCancelled {
                do { try await Task.sleep(for: self?.interval ?? .seconds(2)) } catch { return }
                guard let self, self.job?.id == created.id else { return }
                if self.now() >= created.expires { self.end(); return }
            }
        }
        publish(force: true)
        return true
    }

    func end() {
        guard let ended = job else { return }
        job = nil
        last = nil
        expiry?.cancel()
        fetch.withdrawShared(owner: ended.id)
        reply?.send(SharedJobReply.ended(id: ended.id))
    }

    /// From `fastport-host://job/finished`. Any program of this user can send
    /// it, so it is shown as the job's own claim. False when nothing is shared.
    func report(_ kind: SharedJobStatus.Report) -> Bool {
        guard active != nil else { return false }
        var identity: FileIdentity?
        if case .ready(let value)? = job?.file() { identity = value }
        job?.report = (kind, now(), identity)
        publish(force: true)
        return true
    }

    func attached(_ reply: HostFeatureReply) {
        attachment = reply
        watching = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: self?.interval ?? .seconds(2)) } catch { return }
                self?.publish()
            }
        }
    }

    func receive(_ payload: Data) {
        guard let request = try? JSONDecoder().decode(SharedJobRequest.self, from: payload) else { return }
        reply = attachment
        switch request {
        case .refresh: publish(force: true)
        case .requestFile(let id):
            guard active?.id == id else { reply?.send(SharedJobReply.ended(id: id)); return }
            fetch.offerShared(owner: id)
        case .showWindow(let id):
            guard let job = active, job.id == id else { reply?.send(SharedJobReply.ended(id: id)); return }
            reply?.send(SharedJobReply.windowResult(id: id, shown: job.window.map(windows.show) ?? false))
        }
    }

    /// A stream restart and a lost link both end here. The job itself goes on.
    func detached() {
        (attachment, reply) = (nil, nil)
        last = nil
        watching?.cancel()
    }

    func pairingEnded() { end() }

    private var active: SharedJob? {
        if let job, now() >= job.expires { end() }
        return job
    }

    private func shared(_ id: UUID) -> Result<URL, FileRefusal> {
        guard let job = active, job.id == id else { return .failure(.ended) }
        switch job.file() {
        case .ready: return .success(job.url)
        case .none: return .failure(.missing)
        case .refused: return .failure(.unsupported)
        case .unavailable: return .failure(.unreadable)
        }
    }

    private func publish(force: Bool = false) {
        guard let reply else { return }
        guard let job = active else {
            if force { reply.send(SharedJobReply.ended(id: nil)) }
            return
        }
        var status = job.status(now: now())
        if status.file == .ready, !job.seen { self.job?.seen = true }
        status.hasWindow = status.hasWindow && windows.allowed
        // Elapsed time is counted on the phone. Only a real change needs a message.
        var comparable = status
        comparable.quiet = nil
        comparable.remaining = 0
        guard force || comparable != last else { return }
        last = comparable
        reply.send(SharedJobReply.job(status))
    }
}
