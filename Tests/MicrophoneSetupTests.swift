// Runs from the repository root. Uses a fake HAL and a temporary folder in place
// of /Library. Nothing is installed and Installer never opens.
import AppKit
import CoreAudio
import os

private final class FakeHAL: MicrophoneHAL {
    struct State {
        var loaded = false
        var refuses = false
        var commands: [UInt8] = []
        var selections = 0
        /// One session at a time, as in Microphone/Driver.c.
        var owner: Data?
        var refused = 0
    }
    /// Runs on the main actor while a session is being opened.
    let opening = OSAllocatedUnfairLock<(@MainActor @Sendable () -> Void)?>(initialState: nil)
    let state = OSAllocatedUnfairLock(initialState: State())
    func microphone() -> UInt32? { state.withLock { $0.loaded ? 20 : nil } }
    func resolve(_ uid: String) -> UInt32? { 10 }
    func uid(of device: UInt32) -> String? { "original" }
    func alive(_ device: UInt32) -> Bool { true }
    func defaultInput() -> UInt32? { 10 }
    func select(_ device: UInt32) -> OSStatus { state.withLock { $0.selections += 1 }; return noErr }
    func write(_ packet: Data, to device: UInt32) -> OSStatus {
        let command = packet.first ?? 0
        if command == 1, let hook = opening.withLock({ hook in defer { hook = nil }; return hook }) {
            MainActor.assumeIsolated { hook() }
        }
        return state.withLock {
            $0.commands.append(command)
            let token = packet.dropFirst().prefix(16)
            guard !$0.refuses, command == 1 ? $0.owner == nil : $0.owner == Data(token) else {
                $0.refused += 1
                return kAudioHardwareIllegalOperationError
            }
            if command == 1 { $0.owner = Data(token) } else if command == 3 { $0.owner = nil }
            return noErr
        }
    }
}

private func check(_ condition: Bool, _ message: String, line: Int = #line) {
    guard !condition else { return }
    FileHandle.standardError.write(Data("MicrophoneSetup line \(line): \(message)\n".utf8))
    exit(1)
}

@main @MainActor
private enum MicrophoneSetupTests {
    static let files = FileManager.default

    static func main() async throws {
        let work = files.temporaryDirectory.appendingPathComponent("fastport-setup-\(UUID().uuidString)")
        try files.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: work) }
        states()
        try guided(work)
        try await oneWriter(work)
        signatures()
        try await packages(work)
        viewer()
        print("Microphone setup passed (every state, silent test, one writer, signature checks, viewer text)")
    }

    /// Every combination of file, version, load and test result gives one state.
    static func states() {
        var seen: [MicrophoneSetupState: Int] = [:]
        for installed in [nil, "1.0", "0.9"] as [String?] {
            for package in [nil, "1.0"] as [String?] {
                for loaded in [false, true] {
                    for fresh in [false, true] {
                        for test in [nil, noErr, -1] as [OSStatus?] {
                            let state = MicrophoneFacts(installedVersion: installed, installedSinceStart: fresh,
                                                        loaded: loaded, packageVersion: package, testStatus: test).state
                            let expected: MicrophoneSetupState =
                                installed == nil ? .missing :
                                !loaded ? (fresh ? .restart : .notLoaded) :
                                test == -1 ? .rejected :
                                package != nil && package != installed ? .update :
                                test == noErr ? .ready : .untested
                            check(state == expected, "\(state) is not \(expected)")
                            check(!state.allowsSharing || (loaded && installed != nil && test != -1), "\(state) offers sharing")
                            seen[state, default: 0] += 1
                        }
                    }
                }
            }
        }
        check(seen.count == MicrophoneSetupState.allCases.count && seen.values.reduce(0, +) == 72, "coverage \(seen)")
    }

    static func install(_ version: String, at driver: URL) throws {
        let contents = driver.appendingPathComponent("Contents")
        try? files.removeItem(at: driver)
        try files.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist = contents.appendingPathComponent("Info.plist")
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": version], format: .xml, options: 0).write(to: plist)
        // Packages keep the build date, so an old date must not look old.
        try files.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_577_836_800)], ofItemAtPath: plist.path)
    }

    /// One person's path: nothing, installed, restarted, tested, refused, removed.
    static func guided(_ work: URL) throws {
        let hal = FakeHAL()
        let driver = work.appendingPathComponent("FastPortMicrophone.driver")
        var opened: [URL] = []
        func setup(started: Date) -> MicrophoneSetup {
            MicrophoneSetup(driver: driver, resources: nil, output: MicrophoneOutput(hal: hal), started: started) { opened.append($0) }
        }
        let before = setup(started: Date().addingTimeInterval(-3600))
        check(before.state == .missing && before.package == nil, "clean Mac")
        before.test()
        check(hal.state.withLock { $0.commands.isEmpty }, "tested a driver that is not there")
        try install("1.0", at: driver)
        before.refresh()
        check(before.state == .restart, "just installed is \(before.state)")

        let after = setup(started: Date().addingTimeInterval(3600))
        check(after.state == .notLoaded, "still missing after a restart is \(after.state)")
        hal.state.withLock { $0.loaded = true }
        after.refresh()
        check(after.state == .untested && hal.state.withLock { $0.commands.isEmpty }, "looking must not open a session")
        after.test()
        // Open, then close. No audio, no keep-alive, no change of input.
        check(after.state == .ready && hal.state.withLock { $0.commands == [1, 3] && $0.selections == 0 }, "silent test")
        hal.state.withLock { $0.refuses = true }
        after.test()
        check(after.state == .rejected, "refusal is \(after.state)")
        try install("1.1", at: driver)
        after.refresh()
        check(after.state == .untested, "an old result survived a new driver")
        try files.removeItem(at: driver)
        after.refresh()
        check(after.state == .missing && opened.isEmpty, "removed")
        check(MicrophoneSetup.systemStart() < Date() && MicrophoneSetup.systemStart() > .distantPast, "system start")
    }

    /// Wired as in the app. The viewer's session starts through the same writer.
    static func oneWriter(_ work: URL) async throws {
        let hal = FakeHAL()
        hal.state.withLock { $0.loaded = true }
        let driver = work.appendingPathComponent("FastPortMicrophone.driver")
        try install("1.0", at: driver)
        let displays = VirtualDisplayManager(isEnabled: false, preset: .p1080, hiDPI: false, isSupported: false) { _, _ in
            throw VirtualDisplayError.unsupported
        }
        let companion = HostCompanion(displays: displays, output: MicrophoneOutput(hal: hal))
        companion.register(MicrophoneSetupFeature(companion: companion, driver: driver, resources: nil))
        let setup = companion.feature(MicrophoneSetupFeature.self)!.setup
        func sent() -> [UInt8] { hal.state.withLock { let sent = $0.commands; $0.commands = []; return sent } }
        setup.test()
        check(setup.state == .ready && sent() == [1, 3], "test before the viewer")

        // The panel's button still reads the old status here. The writer knows better.
        try companion.output.start(useAsDefault: false)
        let owner = hal.state.withLock { $0.owner }
        check(!companion.status.microphone && owner != nil && sent() == [1], "viewer's session")
        for _ in 0..<3 { setup.test() }
        check(sent().isEmpty && setup.state == .ready, "tested over the viewer's session: \(setup.state)")
        companion.output.push(Data(count: 480))
        for _ in 0..<200 where hal.state.withLock({ $0.commands.isEmpty }) { try await Task.sleep(for: .milliseconds(5)) }
        check(sent() == [2] && hal.state.withLock { $0.owner == owner && $0.refused == 0 }, "the viewer lost its session")

        // A test that arrives while the viewer's session is still opening.
        companion.output.stop()
        check(sent() == [3], "viewer stopped")
        let asked = OSAllocatedUnfairLock(initialState: false)
        hal.opening.withLock { $0 = { setup.test(); asked.withLock { $0 = true } } }
        try companion.output.start(useAsDefault: false)
        check(asked.withLock { $0 } && sent() == [1] && setup.state == .ready, "the test got in first")
        check(hal.state.withLock { $0.owner != nil && $0.refused == 0 }, "the viewer was refused")

        // Free again, and a test never holds on to the driver.
        companion.output.stop()
        setup.test()
        try companion.output.start(useAsDefault: false)
        check(sent() == [3, 1, 3, 1] && hal.state.withLock { $0.owner != nil && $0.refused == 0 && $0.selections == 0 }, "after the viewer")
        companion.output.stop()
    }

    static func signatures() {
        func report(_ status: String, _ leaf: String) -> String {
            "Package \"FastPortMicrophone-1.0.pkg\":\n   Status: \(status)\n   Notarization: trusted by the Apple notary service\n   Certificate Chain:\n    1. \(leaf)\n       Expires: 2030-02-01 22:12:15 +0000\n    2. Developer ID Certification Authority\n"
        }
        let good = "signed by a developer certificate issued by Apple for distribution"
        let ours = "Developer ID Installer: Example (6T4Q524WV2)"
        check(MicrophonePackage.trusted(report(good, ours)), "our own signature")
        for bad in [report(good, "Developer ID Installer: Example (6ZE93BN9HZ)"),
                    report(good, "Developer ID Installer: (6T4Q524WV2) Example (6ZE93BN9HZ)"),
                    report(good, "Apple Development: Example (6T4Q524WV2)"),
                    report("signed by untrusted certificate", ours), report("signed Apple Software", "Software Update"),
                    report("no signature", ours), report("package is invalid (checksum did not verify)", ours), ""] {
            check(!MicrophonePackage.trusted(bad), "accepted: \(bad)")
        }
    }

    /// The real script and the real system check. The packages are never opened.
    static func packages(_ work: URL) async throws {
        let resources = work.appendingPathComponent("Resources")
        let script = Process()
        script.executableURL = URL(fileURLWithPath: "/bin/bash")
        script.arguments = ["Microphone/package.sh", resources.path]
        script.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasSuffix("_IDENTITY") }
        script.standardOutput = FileHandle.nullDevice
        try script.run()
        script.waitUntilExit()
        check(script.terminationStatus == 0, "package.sh failed")

        let hal = FakeHAL()
        hal.state.withLock { $0.loaded = true }
        let driver = work.appendingPathComponent("FastPortMicrophone.driver")
        try install("0.9", at: driver)
        var opened: [URL] = []
        let setup = MicrophoneSetup(driver: driver, resources: resources, output: MicrophoneOutput(hal: hal)) { opened.append($0) }
        check(setup.package?.version == "1.0" && setup.state == .update, "bundled version")
        await setup.install()
        check(setup.refusedPackage && opened.isEmpty, "opened an unsigned package")

        let handle = try FileHandle(forWritingTo: setup.package!.url)
        try handle.seek(toOffset: 200)
        try handle.write(contentsOf: Data(repeating: 0xFF, count: 64))
        try handle.close()
        await setup.install()
        check(setup.refusedPackage && opened.isEmpty, "opened an altered package")

        // A valid signature that belongs to someone else, when Xcode is here.
        let other = URL(fileURLWithPath: "/Applications/Xcode.app/Contents/Resources/Packages/MobileDeviceDevelopment.pkg")
        if files.fileExists(atPath: other.path) {
            do {
                try await MicrophonePackage(url: other, version: "1").verify()
                check(false, "accepted Apple's own package as ours")
            } catch {}
        }
        check(MicrophonePackage.find(in: work.appendingPathComponent("nowhere")) == nil, "no resources")
    }

    static func viewer() {
        let model = MicrophoneSetupModel()
        let fallback = MicrophoneSetupModel.text(nil)
        for state in MicrophoneSetupState.allCases {
            model.receive(try! JSONEncoder().encode(MicrophoneSetupStatus(state: state.rawValue)))
            check(model.state == state, "state \(state)")
            check(state.allowsSharing == (MicrophoneSetupModel.text(state) == fallback), "text for \(state)")
        }
        model.receive(Data("{\"state\":\"from a newer Mac\"}".utf8))
        check(model.state == nil, "unknown state")
        model.receive(nil)
        check(model.state == nil, "detached")
    }
}
