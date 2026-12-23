import AppKit
import CoreAudio
import Darwin

/// Reads what is installed. It never installs, removes or restarts anything.
struct MicrophoneFacts: Equatable {
    var installedVersion: String?
    var installedSinceStart = false
    var loaded = false
    var packageVersion: String?
    /// Result of the last test session, nil when none ran since the driver changed.
    var testStatus: OSStatus?

    var state: MicrophoneSetupState {
        guard let installedVersion else { return .missing }
        guard loaded else { return installedSinceStart ? .restart : .notLoaded }
        if let testStatus, testStatus != noErr { return .rejected }
        if let packageVersion, packageVersion != installedVersion { return .update }
        return testStatus == noErr ? .ready : .untested
    }
}

/// The driver package that may come inside the app.
struct MicrophonePackage: Equatable, Sendable {
    enum Problem: Error { case untrusted }
    private static let team = "6T4Q524WV2"
    let url: URL
    let version: String

    /// `FastPortMicrophone-1.0.pkg`, as written by Microphone/package.sh.
    static func find(in folder: URL?) -> Self? {
        guard let folder, let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return nil }
        for url in files where url.pathExtension == "pkg" && url.lastPathComponent.hasPrefix("FastPortMicrophone-") {
            let version = url.deletingPathExtension().lastPathComponent.dropFirst("FastPortMicrophone-".count)
            if !version.isEmpty { return Self(url: url, version: String(version)) }
        }
        return nil
    }

    /// Unsigned, altered, or signed by anyone else throws.
    func verify() async throws {
        let url = url
        let (code, text) = await Task.detached { () -> (Int32, String) in
            let tool = Process()
            let pipe = Pipe()
            tool.executableURL = URL(fileURLWithPath: "/usr/sbin/pkgutil")
            tool.arguments = ["--check-signature", url.path]
            tool.standardOutput = pipe
            tool.standardError = FileHandle.nullDevice
            guard (try? tool.run()) != nil else { return (-1, "") }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            tool.waitUntilExit()
            return (tool.terminationStatus, String(decoding: data, as: UTF8.self))
        }.value
        guard code == 0, Self.trusted(text) else { throw Problem.untrusted }
    }

    static func trusted(_ report: String) -> Bool {
        let lines = report.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let status = "Status: signed by a developer certificate issued by Apple for distribution"
        guard lines.filter({ $0.hasPrefix("Status:") }) == [status],
              let leaf = lines.first(where: { $0.hasPrefix("1. ") }) else { return false }
        return leaf.hasPrefix("1. Developer ID Installer: ") && leaf.hasSuffix(" (\(team))")
    }
}

@MainActor
final class MicrophoneSetup: ObservableObject {
    nonisolated static let driver = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/HAL/FastPortMicrophone.driver")

    @Published private(set) var facts = MicrophoneFacts()
    @Published private(set) var refusedPackage = false
    private(set) var package: MicrophonePackage?
    private(set) var driver: URL
    /// The writer that also carries the viewer's audio. A second one would not
    /// know that the microphone is in use.
    private let output: MicrophoneOutput
    private let started: Date
    private let resources: URL?
    private let open: (URL) -> Void
    private var tested: (status: OSStatus, version: String?)?

    var state: MicrophoneSetupState { facts.state }

    init(driver: URL = MicrophoneSetup.driver, resources: URL? = Bundle.main.resourceURL,
         output: MicrophoneOutput, started: Date = MicrophoneSetup.systemStart(),
         open: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        (self.driver, self.resources, self.output, self.started, self.open) = (driver, resources, output, started, open)
        refresh()
    }

    func refresh() {
        package = MicrophonePackage.find(in: resources)
        var next = MicrophoneFacts(loaded: output.isInstalled, packageVersion: package?.version)
        let plist = driver.appendingPathComponent("Contents/Info.plist")
        if let data = try? Data(contentsOf: plist),
           let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            next.installedVersion = info["CFBundleShortVersionString"] as? String ?? "?"
            // Copying keeps the old modification date, so use the time the file arrived.
            let arrived = try? plist.resourceValues(forKeys: [.attributeModificationDateKey]).attributeModificationDate
            next.installedSinceStart = arrived.map { $0 > started } ?? false
        }
        if !next.loaded || tested?.version != next.installedVersion { tested = nil }
        next.testStatus = tested?.status
        if next != facts { facts = next }
    }

    /// Opens and closes one silent session. The Mac's selected input stays as it is.
    /// Does nothing while a viewer uses the microphone, whatever the button shows.
    func test() {
        refresh()
        guard facts.loaded, let status = output.probe() else { return }
        tested = (status, facts.installedVersion)
        refresh()
    }

    /// Hands a verified package to Apple's Installer, which asks for permission itself.
    func install() async {
        refresh()
        refusedPackage = false
        guard let package else { return }
        do {
            try await package.verify()
            open(package.url)
        } catch { refusedPackage = true }
    }

    nonisolated static func systemStart() -> Date {
        var time = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &time, &size, nil, 0) == 0 else { return .distantPast }
        return Date(timeIntervalSince1970: TimeInterval(time.tv_sec))
    }
}

/// Tells an attached viewer what is missing, in place of one fixed sentence.
@MainActor
final class MicrophoneSetupFeature: HostFeature {
    static let name = MicrophoneSetupStatus.name
    let setup: MicrophoneSetup
    private let available: (Bool) -> Void
    private let interval: Duration
    private var watching: Task<Void, Never>?

    /// `available` updates the capability the viewer's switch depends on.
    init(setup: MicrophoneSetup, interval: Duration = .seconds(3), available: @escaping (Bool) -> Void) {
        (self.setup, self.interval, self.available) = (setup, interval, available)
    }

    /// The host's own wiring: one writer for the viewer and the test.
    convenience init(companion: HostCompanion, driver: URL = MicrophoneSetup.driver,
                     resources: URL? = Bundle.main.resourceURL) {
        self.init(setup: MicrophoneSetup(driver: driver, resources: resources, output: companion.output)) { [weak companion] in
            companion?.setMicrophoneAvailable($0)
        }
    }

    func attached(_ reply: HostFeatureReply) {
        watching?.cancel()
        watching = Task { [weak self, interval] in
            var sent: MicrophoneSetupState?
            while !Task.isCancelled {
                guard let self else { return }
                self.setup.refresh()
                let state = self.setup.state
                if state != sent {
                    sent = state
                    reply.send(MicrophoneSetupStatus(state: state.rawValue))
                    self.available(state.allowsSharing)
                }
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
    }

    func receive(_ payload: Data) {}
    func detached() { watching?.cancel(); watching = nil }
}
