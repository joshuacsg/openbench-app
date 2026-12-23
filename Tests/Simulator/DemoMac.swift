// The Mac that Scripts/simulator-rig.sh gives the iOS app to talk to. It is the
// real companion, the real features and a harness engine, on loopback and the
// rig's own ports. Everything that would touch this Mac is a fake: the shared
// ones from CompanionSessionTests.swift, and those below.
//
// One command per connection on the control port: a line in, text out.
import ApplicationServices
import ImageIO
import IOKit.ps

private typealias Lines = [String]

@MainActor
private final class DemoScreens: ScreenCoverSystem {
    let screens = [CoverScreen(id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900)),
                   CoverScreen(id: 71, frame: CGRect(x: 1440, y: 0, width: 1280, height: 800))]
    var canWatchKeys = true
    let keysArrive = true
    var covers: [UInt32] = []
    func isMirrored(_ display: UInt32) -> Bool { false }
    func watch(engine: Int32?, input: @escaping (Int64?) -> Void,
               interrupted: @escaping (ScreenCoverReason) -> Void, tick: @escaping @MainActor () -> Void) -> Bool { true }
    func stopWatching() {}
    func cover(_ screen: CoverScreen) -> Bool { covers.append(screen.id); return true }
    func explain(keys: Bool) {}
    func removeCovers() { covers = [] }
}

@MainActor
private final class DemoFinder: FileSelectionSource {
    var url: URL?
    func allowed(asking: Bool) async -> Bool { true }
    func selected() async -> Result<URL, FileRefusal> { url.map { .success($0) } ?? .failure(.nothingSelected) }
}

@MainActor
private final class DemoWindows: JobWindowSource {
    var allowed = true
    var shown: Lines = []
    func windows() -> [JobWindow] { [] }
    func show(_ window: JobWindow) -> Bool { shown.append(window.title); return true }
}

@MainActor
private final class DemoCheckSurface: RemoteCheckSurface {
    var targetExposed = true
    var region: RemoteCheckRegion? = RemoteCheckRegion(window: CGRect(x: 510, y: 290, width: 420, height: 320),
                                                       display: CGRect(x: 0, y: 0, width: 1440, height: 900))
    func place(on displayID: UInt32) -> RemoteCheckRegion? { displayID == 1 ? region : nil }
}

/// What the fake apps are asked to do, in order.
@MainActor
private final class DemoApp {
    let place = MacPlace(app: .current, bundleID: "com.apple.Safari",
                         window: MacElement(ref: AXUIElementCreateApplication(getpid())))
    let text = "The quick brown fox jumps over the lazy dog."
    var range = NSRange(location: 4, length: 5)
    var focus = "Notes"
    var slowness = 1
    var log: Lines = []
}

@main @MainActor
private final class DemoMac {
    private static let arguments = CommandLine.arguments
    private var lines = 0
    private let work = URL(fileURLWithPath: arguments[1], isDirectory: true)
    private let binary = arguments[2]
    private let displays = VirtualDisplayManager()
    private let output = MicrophoneOutput()
    private lazy var companion = HostCompanion(displays: displays, output: output)
    private let defaults: UserDefaults
    private lazy var engine = EngineControl(defaults: defaults)
    private lazy var period = SharingPeriod(defaults: defaults) { true }
    private let screens = DemoScreens()
    private var covers: ScreenCoverFeature?
    private lazy var cover = ScreenCoverController(system: screens, allowed: false, save: { _ in })
    private let finder = DemoFinder()
    private let windows = DemoWindows()
    private let surface = DemoCheckSurface()
    private let app = DemoApp()
    private let powerSystem = FakePowerSystem()
    private lazy var files = HostFileTransfers(defaults: defaults, journal: work.appendingPathComponent("journal.json"),
                                               finder: finder, windows: windows)
    private lazy var desk = RemoteCheckDesk(
        readPower: { RemoteCheckPower(onBattery: true, percent: 62, idleSleepMinutes: 10, hasLid: true) })
    private lazy var power = HostPowerActions(runner: PowerRunner(system: powerSystem), defaults: defaults) { _ in true }
    private lazy var menus = HostOption("menus", defaults: defaults)
    private lazy var controls = HostOption("controls", defaults: defaults)
    private lazy var clipboard = MacClipboardBridge(companion: companion, board: board)
    private let board = NSPasteboard(name: .init("com.joshiee.fastport.rig"))
    private lazy var undo = ClipboardUndo(board: ClipboardBoard(
        changeCount: { [board] in board.changeCount }, canRead: { true },
        itemTypes: { [board] in board.pasteboardItems?.map { $0.types.map(\.rawValue) } ?? [] },
        text: { [board] in board.string(forType: .string) },
        replace: { [board] in
            let count = board.clearContents()
            return board.setString($0, forType: .string) ? count : nil
        }), defaults: defaults)
    private lazy var setup = MicrophoneSetup(driver: driver, resources: nil, output: output, open: { _ in })
    private var driver: URL { work.appendingPathComponent("Driver.driver") }
    private var pictures: URL { work.appendingPathComponent("pictures", isDirectory: true) }
    private var battery = (percent: 62, charging: false)
    private var batteryChanged: (() -> Void)?
    private var focused: UInt32?
    private var process: Process?
    private var input: Lines = []
    private var partial = Data()
    private var control: NWListener?
    /// Both reach this machine only. The second one is there for the walks
    /// that move from one address of a Mac to another.
    private var routes: [String: Relay] = [:]
    private var shownDisplay = (count: 0, on: false)
    private var watching: Set<AnyCancellable> = []
    private var scene = "desk"
    private var tone: Task<Void, Never>?

    init() {
        let suite = work.appendingPathComponent("defaults").path
        defaults = UserDefaults(suiteName: suite)!
    }

    static func main() {
        setvbuf(stdout, nil, _IOLBF, 0)
        let mac = DemoMac()
        do { try mac.start() } catch { print("demo Mac failed: \(error)"); exit(1) }
        withExtendedLifetime(mac) { RunLoop.main.run() }
    }

    // MARK: - Start

    private func start() throws {
        try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: work.appendingPathComponent("Inbox"), withIntermediateDirectories: true)
        MacCommands.app = (bundleID: "com.apple.Safari", name: "Safari", textFocused: true)
        register()
        paint()
        desk.surface = surface
        desk.$display.sink { [weak self] _ in Task { @MainActor in self?.paint() } }.store(in: &watching)
        engine.onFailure = { print("engine: \($0)") }
        engine.onRestartNeeded = { [weak self] in
            self?.halt()
            self?.launch()
        }
        try listenForCommands()
        for (name, address) in [("first", "127.0.0.1"), ("second", "fe80::1%lo0")] {
            routes[name] = try Relay(address: address, datagrams: [19000, 19001], streams: [19003], offset: 100)
        }
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.followDisplay() }
        }
        guard let code = companion.pairingCode(address: "127.0.0.1") else { throw DemoFailure.pairing }
        print("pairing code \(code)")
        _ = clipboard
        launch()
    }

    private enum DemoFailure: Error { case pairing, port }

    /// The same features, in the same order, as `HostFeatures.install`.
    private func register() {
        companion.register(HostViewOnly(engine: engine, companion: companion))
        let covers = ScreenCoverFeature(cover: cover, temporary: { [displays] in displays.isAdaptive ? displays.id : nil },
                                        virtual: { [] }, engine: { nil })
        companion.register(covers)
        self.covers = covers
        companion.register(MicrophoneSetupFeature(setup: setup, interval: .milliseconds(500)) { [companion] in
            companion.setMicrophoneAvailable($0)
        })
        let audioStop = AudioStopFeature()
        companion.register(audioStop)
        companion.onAudioStop = { audioStop.report(MacAudioStop($0)) }
        companion.onStoppedHere = { audioStop.stoppedHere($0) }
        companion.register(FocusDisplayFeature { [weak self] in self?.focused })
        companion.register(HostPower(read: { [weak self] in
            guard let self else { return [] }
            return [[kIOPSTypeKey: kIOPSInternalBatteryType, kIOPSCurrentCapacityKey: battery.percent,
                     kIOPSMaxCapacityKey: 100, kIOPSIsChargingKey: battery.charging,
                     kIOPSPowerSourceStateKey: battery.charging ? kIOPSACPowerValue : kIOPSBatteryPowerValue]]
        }, observe: { [weak self] changed in
            self?.batteryChanged = changed
            return { self?.batteryChanged = nil }
        }, interval: .seconds(1)))
        companion.register(KeyboardLayoutSource())
        companion.register(HostSharingDeadline(period: period))
        companion.register(InputLeaseHost(input: HeldInput(
            isButtonDown: { _ in true }, isKeyDown: { _ in true },
            releaseButton: { [app] in app.log.append("release button \($0)") },
            releaseKey: { [app] in app.log.append("release key \($0)") })))
        companion.register(ReviewedInputFeature<String>(typer: ReviewedTyper(
            check: { [app] in app.focus == $0 ? nil : .changed },
            post: { [app] text, _ in app.log.append("type \(text)"); return true },
            pressReturn: { [app] _ in app.log.append("return"); return true },
            pause: { [app] in try? await Task.sleep(for: $0 * app.slowness) })) { [app] in .success((app.focus, "Safari", app.focus)) })
        companion.register(StreamPriorityFeature())
        companion.register(undo)
        companion.register(desk)
        companion.register(HostDragCancel(system: .init(
            trusted: { true }, frontmost: { "com.apple.finder" }, leftButtonDown: { true },
            postEscape: { [app] in app.log.append("escape"); return true },
            releaseLeftButton: { [app] in app.log.append("release drag"); return true })))
        companion.register(menuSearch())
        companion.register(textSelection())
        companion.register(nearbyControls())
        files.install(on: companion)
        power.follow(pairing: companion.$enabled)
        power.runner.beforeLock = { [cover] in cover.restore(nil) }
        companion.register(power)
        companion.register(HostHandoff(companion: companion, known: KnownDevices(defaults: defaults)))
    }

    private func menuSearch() -> MenuSearch {
        let paths = [["File", "New Window"], ["File", "New Tab"], ["File", "Close Window"], ["Edit", "Copy"],
                     ["Edit", "Find", "Find…"], ["View", "Zoom In"], ["View", "Zoom Out"], ["Window", "Minimize"]]
        let place = app.place
        return MenuSearch(access: .init(trusted: { true }, place: { place }, entries: { _, _ in
            (paths.map { MenuEntry(path: $0, enabled: $0.last != "Copy") }, false)
        }, run: { [app] _, path in app.log.append("menu \(path.joined(separator: " > "))"); return .done }), option: menus)
    }

    private func textSelection() -> TextSelection {
        let field = TextSelection.Field(place: app.place, element: MacElement(ref: AXUIElementCreateApplication(getpid())))
        return TextSelection(access: .init(trusted: { true }, field: { field }, read: { [app] _ in
            .init(range: app.range, length: app.text.utf16.count, adjustable: true)
        }, text: { [app] in (app.text as NSString).substring(with: $1) }, select: { [app] in
            app.range = $1
            app.log.append("select \($1.location) \($1.length)")
            return true
        }, pause: {}), budget: .seconds(5))
    }

    private func nearbyControls() -> NearbyControls {
        let place = app.place
        return NearbyControls(access: .init(trusted: { true }, place: { place }, display: { id in
            id == 1 ? CGRect(x: 0, y: 0, width: 1440, height: 900) : nil
        }, pointer: { nil }, find: { _, point, _ in
            let names = ["Reload this page", "Show tab overview", "Back", "Forward", "Share"]
            return .init(controls: names.enumerated().map { index, name in
                let frame = CGRect(x: point.x + Double(index * 34) - 60, y: point.y - 12, width: 28, height: 24)
                return .init(element: MacElement(ref: AXUIElementCreateApplication(getpid())), name: name, kind: .button,
                             facts: ControlFacts(role: kAXButtonRole, subrole: nil, name: name, enabled: true,
                                                 protected: false, frame: frame), frame: frame)
            }, unlisted: 1, truncated: false)
        }, press: { [app] _, control, _ in app.log.append("press \(control.name)"); return .done }), option: controls)
    }

    // MARK: - Engine

    private func launch() {
        guard engine.prepare(binary: binary, resume: { [weak self] in self?.launch() }) == .ready else { return }
        let certificate = work.appendingPathComponent("cert.pem")
        try? FileManager.default.removeItem(at: certificate)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["stream", "--fps", "30", "--pixel-bind", "127.0.0.1:19100", "--pen-bind", "127.0.0.1:19101",
                             "--cert-out", certificate.path]
        process.environment = ProcessInfo.processInfo.environment
            .merging(["RUST_LOG": "info", "HARNESS_PICTURES": pictures.path]) { $1 }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            Task { @MainActor in self?.receive(data) }
        }
        engine.configure(process)
        do { try process.run() } catch { print("engine: \(error)"); return }
        self.process = process
        _ = engine.started(process)
        companion.start(certificateURL: certificate)
        period.begin(resuming: false)
    }

    private func halt() {
        engine.detach()
        process?.terminate()
        process?.waitUntilExit()
        process = nil
    }

    private func receive(_ data: Data) {
        engine.receive(data)
        partial.append(data)
        while let end = partial.firstIndex(of: 0x0A) {
            let line = String(decoding: partial[partial.startIndex..<end], as: UTF8.self)
            partial = Data(partial[partial.index(after: end)...])
            if line.hasPrefix("harness ") { input.append(String(line.dropFirst(8))) }
            follow(line)
            print("engine| \(line)")
        }
    }

    /// The engine draws its own pictures here, so it never says that the
    /// capture of the chosen display started. The covers wait for that line.
    private func follow(_ line: String) {
        var lines = EngineLines()
        for plain in lines.append(Data((line + "\n").utf8)) {
            covers?.engineOutput(plain + "\n")
            if plain.contains("SetActiveDisplay") {
                covers?.engineOutput(plain.replacingOccurrences(of: "SetActiveDisplay", with: "encoder starting") + "\n")
            }
        }
    }

    // MARK: - Commands

    private func listenForCommands() throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters, on: 19004)
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .main)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                MainActor.assumeIsolated {
                    let line = String(decoding: data ?? Data(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    let answer = self?.run(line) ?? "gone"
                    connection.send(content: Data((answer + "\n").utf8), contentContext: .finalMessage, isComplete: true,
                                    completion: .contentProcessed { _ in connection.cancel() })
                }
            }
        }
        listener.stateUpdateHandler = { if case .failed(let error) = $0 { print("control port: \(error)"); exit(1) } }
        listener.start(queue: .main)
        control = listener
    }

    private func run(_ line: String) -> String {
        let words = line.split(separator: " ", maxSplits: 2).map(String.init)
        let (name, value) = (words.first ?? "", words.count > 1 ? words[1] : "")
        let rest = words.count > 2 ? words[2] : ""
        let on = value == "on"
        switch name {
        case "code": return companion.pairingKey.map { "FP1|127.0.0.1|\($0.base64EncodedString())" } ?? "none"
        case "state": return state()
        case "input": defer { if value == "clear" { input = [] } }; return input.joined(separator: "\n")
        case "log": defer { if value == "clear" { app.log = [] } }; return app.log.joined(separator: "\n")
        case "picture": scene = value; paint()
        case "stall":
            let file = pictures.appendingPathComponent("stall")
            if on { FileManager.default.createFile(atPath: file.path, contents: nil) }
            else { try? FileManager.default.removeItem(at: file) }
        case "engine":
            if value != "start" { halt() }
            if value != "stop" { launch() }
        case "stop": halt(); companion.stop()
        case "start": launch()
        case "drop": companion.peerLink?.close()
        case "route":
            guard let route = routes[value] else { return "unknown route \(value)" }
            route.silent = rest == "silent"
            route.linkless = rest == "linkless"
            if rest == "cut" { route.cut() }
        case "view-only": engine.viewOnly = on
        case "paired-only": engine.pairedOnly = on
        case "covers": cover.allowed = on
        case "uncover": cover.restore(ScreenCoverReason(rawValue: value) ?? .turnedOff)
        case "battery": battery = (Int(value) ?? 62, rest == "charging"); batteryChanged?()
        case "limit": Task { await period.choose(Int(value) ?? 0) }
        case "driver": try? changeDriver(value)
        case "audio": tone(on)
        case "stop-audio": companion.stopAudio()
        case "lose-audio": companion.loseAudio(value == "output" ? .route : .refused)
        case "stop-microphone": companion.stopPhoneMicrophone()
        case "folder": files.inbox.choose(on ? ApprovedFolder(work.appendingPathComponent("Inbox")) : nil)
        case "inbox":
            let folder = work.appendingPathComponent("Inbox")
            return ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted().map {
                let size = (try? Data(contentsOf: folder.appendingPathComponent($0)).count) ?? -1
                return "\(size) \($0)"
            }.joined(separator: "\n")
        case "image":
            // A picture for the phone's library. iOS knows a screenshot by this comment.
            let size = NSSize(width: 600, height: 400)
            let image = NSImage(size: size, flipped: false) { bounds in
                (value == "screenshot" ? NSColor.systemTeal : .systemOrange).setFill()
                bounds.fill()
                (value as NSString).draw(at: .init(x: 40, y: 180), withAttributes: [.font: NSFont.systemFont(ofSize: 60)])
                return true
            }
            guard let pixels = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
                  let file = CGImageDestinationCreateWithURL(URL(fileURLWithPath: rest) as CFURL, "public.png" as CFString, 1, nil)
            else { return "unknown image \(rest)" }
            let comment = [kCGImagePropertyExifUserComment: value == "screenshot" ? "Screenshot" : "Photo"]
            CGImageDestinationAddImage(file, pixels, [kCGImagePropertyExifDictionary: comment] as CFDictionary)
            CGImageDestinationFinalize(file)
        case "file":
            // Different at every call, so it also stands for a file that changes.
            lines += 1
            try? String(repeating: "Line of version \(lines)\n", count: 20)
                .write(to: work.appendingPathComponent(value), atomically: true, encoding: .utf8)
        case "finder":
            finder.url = value.isEmpty ? nil : work.appendingPathComponent(value)
            files.fetch.allowFinder(finder.url != nil)
        case "job":
            let file = work.appendingPathComponent(rest.isEmpty ? "render.txt" : rest)
            switch value {
            case "share": files.jobs.share(label: "Nightly render", file: file, hours: 2, window: nil)
            case "finished": _ = files.jobs.report(.finished)
            case "failed": _ = files.jobs.report(.failed)
            default: files.jobs.end()
            }
        case "allow":
            if let action = PowerAction(rawValue: value) { Task { await power.allow(action) } }
            else if value == "menus" { menus.isOn = true }
            else if value == "controls" { controls.isOn = true }
            else if value == "undo" { undo.setEnabled(true) }
            else { return "unknown consent \(value)" }
        case "typing": app.slowness = value == "slow" ? 40 : 1
        case "check": value == "close" ? desk.windowClosed() : desk.windowOpened()
        case "covered": surface.targetExposed = !on
        case "select": app.range = NSRange(location: Int(value) ?? 0, length: Int(rest) ?? 0)
        case "focus": app.focus = value; focused = UInt32(value)
        case "app":
            MacCommands.app = (bundleID: value, name: rest, textFocused: true)
        case "copy":
            board.clearContents()
            board.setString([value, rest].joined(separator: " "), forType: .string)
            clipboard.sendCurrent()
        case "paste": return board.string(forType: .string) ?? ""
        case "sharing": clipboard.setSharing(on)
        case "revoke": companion.revoke()
        case "quit": halt(); exit(0)
        default: return "unknown command \(name)"
        }
        return "ok"
    }

    private func state() -> String {
        ["connected \(companion.connected)", "listening \(companion.status.listening)",
         "microphone \(companion.status.microphone) \(output.received.count)", "display \(displays.isAdaptive)",
         "input \(engine.input)", "covers \(screens.covers)", "locks \(powerSystem.locks)",
         "paired only \(engine.pairedOnly)", "sleeps \(powerSystem.sleeps)",
         "limit \(period.limit)", "code \(deskCode)", "notice \(companion.notice ?? "")",
         "sizes \(displays.sizes.map { "\($0.edge)x\($0.aspect)" })"].joined(separator: "\n")
    }

    private var deskCode: String {
        switch desk.display {
        case .code(let value), .word(let value): value
        default: "\(desk.display)"
        }
    }

    private func changeDriver(_ value: String) throws {
        try? FileManager.default.removeItem(at: driver)
        guard value != "remove" else { return }
        let contents = driver.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": "1.0"], format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        if value == "test" { setup.test() }
    }

    /// 20 ms of a quiet 440 Hz tone at a time, as the real source would send.
    private func tone(_ on: Bool) {
        tone?.cancel()
        guard on else { return }
        tone = Task { [weak self] in
            var phase = 0.0
            while !Task.isCancelled {
                let samples = (0..<480).map { _ -> Int16 in
                    phase += 2 * .pi * 440 / 24_000
                    return Int16(sin(phase) * 2_000)
                }
                self?.companion.sendTone(samples.withUnsafeBytes { Data($0) })
                do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
            }
        }
    }

    // MARK: - Pictures

    /// Like the real host, restart the engine when the temporary display comes,
    /// goes or changes size. It is created by the companion, on the fake.
    private func followDisplay() {
        let now = (count: displays.sizes.count, on: displays.isAdaptive)
        guard now != shownDisplay else { return }
        shownDisplay = now
        paint()
        halt()
        launch()
    }

    private var temporarySize: CGSize? {
        guard displays.isAdaptive, let size = displays.sizes.last else { return nil }
        let (long, short) = (Double(size.edge), Double(size.edge) / max(size.aspect, 1 / size.aspect))
        let even = { (value: Double) in (value / 2).rounded() * 2 }
        return size.aspect >= 1 ? CGSize(width: even(long), height: even(short)) : CGSize(width: even(short), height: even(long))
    }

    /// Two desktops as raw pixels, which the harness engine streams in place of
    /// real screens. `desk` and `edited` differ in one window only.
    private func paint() {
        var offered = "1\t0\t1440\t900\tBuilt-in Display\n2\t1440\t1600\t900\tDesk Monitor\n"
        if let size = temporarySize {
            offered += "71\t3040\t\(Int(size.width))\t\(Int(size.height))\tFastPort Display\n"
            write(71, size) { bounds in
                Self.desktop(bounds, tint: NSColor(red: 0.12, green: 0.36, blue: 0.30, alpha: 1), app: "Mail")
                Self.window(bounds.insetBy(dx: 30, dy: 60), "Inbox", ["Travel dates", "Invoice 1042", "Lunch on Thursday?"])
            }
        }
        try? offered.write(to: pictures.appendingPathComponent("displays"), atomically: true, encoding: .utf8)
        write(1, CGSize(width: 1440, height: 900)) { bounds in
            Self.desktop(bounds, tint: NSColor(red: 0.16, green: 0.25, blue: 0.42, alpha: 1), app: "Safari")
            Self.window(CGRect(x: 90, y: 90, width: 620, height: 520), "Quarterly plan", self.scene == "edited"
                ? ["Budget approved: 48,200", "Owner: Priya", "Status: done", "", "Next review on Friday"]
                : ["Budget requested: 45,000", "Owner: Priya", "Status: waiting", "", "Next review on Friday"])
            Self.window(CGRect(x: 780, y: 160, width: 560, height: 420), "Terminal",
                        self.scene == "build" ? ["$ make release", "Compiling 212 files", "Build finished"] : ["$ make release", "Compiling 211 files…"])
            self.checkWindow()
        }
        write(2, CGSize(width: 1600, height: 900)) { bounds in
            Self.desktop(bounds, tint: NSColor(red: 0.30, green: 0.18, blue: 0.36, alpha: 1), app: "Numbers")
            Self.window(CGRect(x: 160, y: 120, width: 900, height: 600), "Second display", ["Region   North   South", "Q1       12.4    9.8"])
            // What a held room picture must never show.
            if self.scene == "secret" { NSColor.magenta.setFill(); bounds.fill() }
        }
    }

    private func checkWindow() {
        guard desk.window != nil else { return }
        let frame = CGRect(x: 510, y: 290, width: 420, height: 320)
        NSColor.white.setFill()
        frame.fill()
        let (text, size): (String, CGFloat) = switch desk.display {
        case .waiting: ("Start the check on your phone.", 20)
        case .code(let code): (code, 92)
        case .word(let word): (word, 64)
        case .target: ("", 1)
        case .done: ("The check has ended", 24)
        }
        if case .target = desk.display {
            NSColor.systemBlue.setFill()
            let centre = RemoteCheckLayout.targetCentre, radius = RemoteCheckLayout.targetRadius
            NSBezierPath(ovalIn: CGRect(x: frame.minX + centre.x - radius, y: frame.minY + centre.y - radius,
                                        width: radius * 2, height: radius * 2)).fill()
        }
        let string = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: size, weight: .bold),
                                                                   .foregroundColor: NSColor.black])
        string.draw(at: CGPoint(x: frame.midX - string.size().width / 2, y: frame.midY - string.size().height / 2))
    }

    private func write(_ id: Int, _ size: CGSize, draw: @escaping (CGRect) -> Void) {
        let (width, height) = (Int(size.width), Int(size.height))
        var pixels = Data(count: width * height * 4)
        pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            else { return }
            context.translateBy(x: 0, y: size.height)
            context.scaleBy(x: 1, y: -1)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
            draw(CGRect(origin: .zero, size: size))
            NSGraphicsContext.restoreGraphicsState()
        }
        try? pixels.write(to: pictures.appendingPathComponent("\(id).bgra"), options: .atomic)
    }

    private static func desktop(_ bounds: CGRect, tint: NSColor, app: String) {
        tint.setFill()
        bounds.fill()
        NSColor(white: 1, alpha: 0.85).setFill()
        CGRect(x: 0, y: 0, width: bounds.width, height: 26).fill()
        text("  \(app)   File   Edit   View   Window   Help", at: CGPoint(x: 10, y: 4), size: 14, .black)
    }

    private static func window(_ frame: CGRect, _ title: String, _ lines: Lines) {
        NSColor(white: 0.97, alpha: 1).setFill()
        NSBezierPath(roundedRect: frame, xRadius: 10, yRadius: 10).fill()
        NSColor(white: 0.86, alpha: 1).setFill()
        NSBezierPath(roundedRect: CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: 34), xRadius: 10, yRadius: 10).fill()
        for (index, colour) in [NSColor.systemRed, .systemYellow, .systemGreen].enumerated() {
            colour.setFill()
            NSBezierPath(ovalIn: CGRect(x: frame.minX + 12 + Double(index) * 20, y: frame.minY + 11, width: 12, height: 12)).fill()
        }
        text(title, at: CGPoint(x: frame.minX + 90, y: frame.minY + 8), size: 15, .black)
        for (index, line) in lines.enumerated() {
            text(line, at: CGPoint(x: frame.minX + 24, y: frame.minY + 60 + Double(index) * 34), size: 22, .black)
        }
    }

    private static func text(_ string: String, at point: CGPoint, size: CGFloat, _ colour: NSColor) {
        NSAttributedString(string: string, attributes: [.font: NSFont.systemFont(ofSize: size, weight: .medium), .foregroundColor: colour])
            .draw(at: point)
    }
}

private extension HostCompanion {
    var peerLink: CompanionLink? { link }
    func sendTone(_ bytes: Data) { audio.emit?(bytes) }
    func loseAudio(_ why: SourceFailure) { audio.onInterruption?(why) }
}
