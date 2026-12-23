// Drives the real control pipe against a stand-in engine: a shell script that
// answers --help and the control lines. No capture, input or app settings.
import Foundation

@main
@MainActor
private enum EngineControlTests {
    static let work = FileManager.default.temporaryDirectory.appendingPathComponent("engine-\(UUID().uuidString)")

    static func main() async throws {
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        try await unsupported()
        try await liveSwitch()
        try await splitLines()
        try await noAnswer()
        try await wrongAnswers()
        try await silentLaunch()
        try await earlyExit()
        try await pairedOnly()
        try await savedSwitches()
        try await newPairing()
        print("EngineControl checks passed")
    }

    // MARK: - Checks

    static func unsupported() async throws {
        let old = try script("old", help: "--fps --bitrate", body: "sleep 30")
        let control = make()
        try await probe(control, old)
        precondition(control.support == .init(help: "") && control.support?.inputGate == false)
        precondition(control.prepare(binary: old, resume: {}) == .ready)
        let process = process(old)
        control.configure(process)
        precondition(process.arguments == ["stream"])

        control.viewOnly = true
        precondition(control.isBlocking)
        guard case .refused(let reason) = control.prepare(binary: old, resume: {}) else { fatalError("started unprotected") }
        precondition(reason.hasPrefix("View only is on"))
        control.viewOnly = false
        control.pairedOnly = true
        control.viewerKey = { Data(repeating: 7, count: 32) }
        guard case .refused = control.prepare(binary: old, resume: {}) else { fatalError("started unprotected") }

        // Replacing the file asks again. One that hangs or fails has no support.
        _ = try script("old", help: Self.help, body: "sleep 30")
        try await probe(control, old)
        precondition(control.support?.viewerAuth == true)
        let hung = try write("hung", "exec sleep 30")
        let start = ContinuousClock.now
        try await probe(control, hung)
        precondition(control.support?.inputGate == false && ContinuousClock.now - start < .seconds(7))
        let failing = try write("failing", "echo '\(Self.help)'; exit 1")
        try await probe(control, failing)
        precondition(control.support?.inputGate == false)
        print("Passed detection: present, absent, replaced, hung and failing engines")
    }

    static func liveSwitch() async throws {
        let engine = try await launch("live", body: Self.answering)
        try await engine.wait { $0.input == .allowed }
        precondition(!engine.control.isBlocking)
        for blocked in [true, false, true] {
            engine.control.viewOnly = blocked
            precondition(engine.control.input == .applying && engine.control.isBlocking)
            try await engine.wait { $0.input == (blocked ? .blocked : .allowed) }
            precondition(engine.control.isBlocking == blocked)
        }
        // Quick changes settle on the last one.
        for blocked in [false, true, false, true, false] { engine.control.viewOnly = blocked }
        try await engine.wait { $0.input == .allowed }
        try await Task.sleep(for: .milliseconds(1300))
        precondition(engine.process.isRunning && engine.failures.isEmpty && engine.control.input == .allowed)
        engine.control.detach()
        // The end of the pipe is the engine's cue. This one exits.
        try await until("engine didn't see the pipe close") { !engine.process.isRunning }
        print("Passed live changes without a restart, and the closed pipe")
    }

    static func splitLines() async throws {
        let engine = try await launch("split", body: #"""
        while read -r line; do
          seq=$(echo "$line" | sed -E 's/.*"seq":([0-9]+).*/\1/')
          state=$(echo "$line" | sed -E 's/.*"input":"([a-z]+)".*/\1/')
          printf '\342\200'; sleep 0.05; printf '\246 log\ncontrol a'; sleep 0.05
          printf 'ck seq=%s inp' "$seq"; sleep 0.05
          printf 'ut=%s\nnext' "$state"; sleep 0.05; printf ' line\n'
        done
        """#)
        try await engine.wait { $0.input == .allowed }
        engine.control.viewOnly = true
        try await engine.wait { $0.input == .blocked }
        engine.finish()
        print("Passed acknowledgements split across reads and inside a character")
    }

    static func noAnswer() async throws {
        // Acknowledges the launch, then nothing.
        let engine = try await launch("mute", body: Self.answerOnce + "\nexec sleep 30")
        try await engine.wait { $0.input == .allowed }
        let start = ContinuousClock.now
        engine.control.viewOnly = true
        try await until("engine kept running") { !engine.process.isRunning }
        let elapsed = ContinuousClock.now - start
        precondition(elapsed > .milliseconds(800) && elapsed < .milliseconds(1200), "stopped after \(elapsed)")
        precondition(engine.failures == ["Couldn’t block input. Stream was stopped."])
        precondition(engine.control.input == .idle && engine.control.isBlocking && engine.control.viewOnly)
        print("Passed: no acknowledgement stopped the engine after \(elapsed)")
    }

    static func wrongAnswers() async throws {
        let engine = try await launch("wrong", body: Self.answerOnce + #"""

        read -r line
        seq=$(echo "$line" | sed -E 's/.*"seq":([0-9]+).*/\1/')
        echo "control ack seq=$seq input=allowed"
        echo "control ack seq=$((seq - 1)) input=blocked"
        echo "control ack seq=1 input=blocked"
        echo "control rejected input=blocked"
        echo "viewer said control ack seq=$seq input=blocked"
        exec sleep 30
        """#)
        try await engine.wait { $0.input == .allowed }
        engine.control.viewOnly = true
        try await Task.sleep(for: .milliseconds(600))
        precondition(engine.control.input == .applying)
        try await until("engine kept running") { !engine.process.isRunning }
        precondition(engine.failures.count == 1 && engine.control.input != .blocked)
        print("Passed: stale, contradicting and quoted acknowledgements ignored")
    }

    static func silentLaunch() async throws {
        let engine = try await launch("silent", body: "exec sleep 30")
        precondition(engine.control.input == .applying)
        try await until("engine kept running", within: .seconds(7)) { !engine.process.isRunning }
        precondition(engine.failures == ["The streaming engine didn’t respond. Stream was stopped."])
        print("Passed: an engine that never confirms its settings is stopped")
    }

    static func earlyExit() async throws {
        let engine = try await launch("exit", body: "exit 0")
        try await until("engine kept running") { !engine.process.isRunning }
        // Writing to the dead engine would end this process without F_SETNOSIGPIPE.
        for blocked in [true, false, true] { engine.control.viewOnly = blocked }
        engine.control.revoke()
        engine.control.detach(engine.process)
        precondition(engine.control.input == .idle && engine.failures.isEmpty)
        // An older process going away must not detach a newer one.
        let next = try await launch("exit-next", body: Self.answering)
        next.control.detach(engine.process)
        try await next.wait { $0.input == .allowed }
        next.finish()
        print("Passed: an engine that exits early doesn't take the app with it")
    }

    static func pairedOnly() async throws {
        let key = Data((0..<32).map { $0 })
        let log = work.appendingPathComponent("lines").path
        let engine = try await launch("paired", body: "ps -Eww -p $$ >'\(log).ps'\n" + Self.recording(log)) {
            $0.pairedOnly = true
            $0.viewerKey = { key }
        }
        try await engine.wait { $0.input == .allowed }
        engine.control.viewOnly = true
        try await engine.wait { $0.input == .blocked }
        engine.control.revoke()
        try await until("no revoke") { (try? lines(log).count) == 3 }
        let sent = try lines(log)
        let auth = sent[0]["auth"] as? [String: String]
        precondition(auth == ["mode": "required", "key": key.base64EncodedString()])
        precondition(sent[0]["input"] as? String == "allowed")
        precondition(sent[1]["auth"] == nil && sent[1]["input"] as? String == "blocked")
        precondition(sent[2]["input"] == nil && sent[2]["auth"] as? [String: Bool] == ["revoke": true])
        let order = sent.compactMap { $0["seq"] as? UInt64 }
        precondition(order.count == 3 && order[1] == order[0] + 1 && order[2] == order[1] + 1)
        let visible = try String(contentsOfFile: log + ".ps", encoding: .utf8)
        precondition(visible.contains("--control-stdin") && !visible.contains(key.base64EncodedString()))
        engine.finish()

        // An unanswered revoke stops the engine too.
        let mute = try await launch("paired-mute", body: Self.answerOnce + "\nexec sleep 30") {
            $0.pairedOnly = true
            $0.viewerKey = { key }
        }
        try await mute.wait { $0.input == .allowed }
        mute.control.revoke()
        try await until("engine kept running") { !mute.process.isRunning }
        precondition(mute.failures.count == 1)

        // The Keychain may lock after the initial check but before the engine
        // receives its settings. No command may start an unpaired stream.
        let withheldLog = work.appendingPathComponent("withheld").path
        var readOnce = false
        let withheld = try await launch("key-unavailable", body: Self.recording(withheldLog)) {
            $0.pairedOnly = true
            $0.viewerKey = {
                defer { readOnce = true }
                return readOnce ? nil : key
            }
        }
        defer { withheld.finish() }
        try await until("key vanished but the stream started") { !withheld.process.isRunning }
        precondition(withheld.failures.count == 1 && ((try? lines(withheldLog)) ?? []).isEmpty)
        print("Passed: the key travels once, only through the pipe, and revoking is confirmed")
    }

    static func savedSwitches() async throws {
        let defaults = VolatileDefaults()
        let first = EngineControl(defaults: defaults)
        precondition(!first.viewOnly && !first.pairedOnly && !first.isBlocking)
        first.viewOnly = true
        first.pairedOnly = true
        let second = EngineControl(defaults: defaults)
        precondition(second.viewOnly && second.pairedOnly && second.isBlocking)
        let engine = try script("saved", help: Self.help, body: Self.answering)
        try await probe(second, engine)
        guard case .refused(let reason) = second.prepare(binary: engine, resume: {}) else { fatalError("no key") }
        precondition(reason.hasPrefix("Pair a viewer first"))
        print("Passed saved switches")
    }

    /// A new pairing is protected as soon as the engine is known to manage it,
    /// and only then. An older pairing keeps its setting.
    static func newPairing() async throws {
        let able = try script("able", help: Self.help, body: Self.answering)
        let old = try script("unable", help: "--fps", body: "sleep 30")
        let key = Data(repeating: 7, count: 32)

        // Paired while the engine is still being asked. The launch that waits
        // for the same answer already has the switch.
        let early = make()
        early.viewerKey = { key }
        var resumed = false
        precondition(early.prepare(binary: able, resume: { resumed = early.pairedOnly }) == .checking)
        early.protectNewPairing()
        precondition(!early.pairedOnly && !early.keepsOthersOut, "claimed a protection nobody confirmed")
        try await until("no answer") { early.support != nil }
        precondition(resumed && early.pairedOnly && early.keepsOthersOut)

        // macOS held up the first launch, so the first answer was none. Pairing
        // asks again without waiting for Stream.
        let slow = work.appendingPathComponent("slow").path
        let late = make()
        _ = try write("late", "[ -e '\(slow)' ] || { touch '\(slow)'; exit 1; }; echo '\(Self.help)'")
        let path = work.appendingPathComponent("late").path
        try await probe(late, path)
        precondition(late.support?.viewerAuth == false && !late.pairedOnly)
        late.protectNewPairing()
        try await until("not asked again") { late.pairedOnly }

        // Still no answer when the app quits. The next launch settles it.
        let defaults = VolatileDefaults()
        let first = EngineControl(defaults: defaults)
        try await probe(first, try write("dead", "exit 1"))
        first.protectNewPairing()
        try await until("no second answer") { first.check(binary: work.appendingPathComponent("dead").path) != nil }
        precondition(!first.pairedOnly, "on for an engine that never answered")
        guard case .refused = first.prepare(binary: work.appendingPathComponent("dead").path, resume: {}) else {
            preconditionFailure("an unanswered capability check started an unprotected new pairing")
        }
        let second = EngineControl(defaults: defaults)
        try await probe(second, able)
        precondition(second.pairedOnly)

        // An engine that can't: off, and the pairing is an old one from then on.
        let unable = make()
        unable.protectNewPairing()
        try await probe(unable, old)
        precondition(!unable.pairedOnly && !unable.keepsOthersOut)
        try await probe(unable, able)
        precondition(!unable.pairedOnly, "switched on for an older pairing")

        // Nothing was paired here, or the pairing is gone, or the owner decided.
        let untouched = make()
        try await probe(untouched, able)
        precondition(!untouched.pairedOnly)
        for change in [{ (control: EngineControl) in control.revoke() },
                       { control in control.pairedOnly = true; control.pairedOnly = false }] {
            let control = make()
            control.protectNewPairing()
            change(control)
            try await probe(control, able)
            precondition(!control.pairedOnly)
        }
        let known = make()
        try await probe(known, able)
        known.protectNewPairing()
        precondition(known.pairedOnly)
        print("Passed: a new pairing is protected once the engine answers, an older one never")
    }

    // MARK: - Stand-in engine

    static let help = "--control-stdin Supports: input-gate, viewer-auth."

    static let answerOnce = #"""
    read -r line
    seq=$(echo "$line" | sed -E 's/.*"seq":([0-9]+).*/\1/')
    state=$(echo "$line" | sed -E 's/.*"input":"([a-z]+)".*/\1/')
    echo "control ack seq=$seq auth=required input=$state"
    """#

    static let answering = recording("/dev/null")

    static func recording(_ path: String) -> String {
        #"""
        while read -r line; do
          seq=$(echo "$line" | sed -E 's/.*"seq":([0-9]+).*/\1/')
          case "$line" in
            *'"revoke"'*) echo "control ack seq=$seq auth=revoked" ;;
            *) echo "control ack seq=$seq input=$(echo "$line" | sed -E 's/.*"input":"([a-z]+)".*/\1/')" ;;
          esac
          echo "$line" >> 'LOG'
        done
        """#.replacingOccurrences(of: "LOG", with: path)
    }

    static func write(_ name: String, _ body: String) throws -> String {
        let url = work.appendingPathComponent(name)
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    static func script(_ name: String, help: String, body: String) throws -> String {
        try write(name, "if [ \"$2\" = --help ]; then echo '\(help)'; exit 0; fi\n" + body)
    }

    static func lines(_ path: String) throws -> [[String: Any]] {
        try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").map {
            try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
        }
    }

    // MARK: - Harness

    @MainActor
    final class Running {
        let control: EngineControl
        let process: Process
        var failures: [String] = []

        init(_ control: EngineControl, _ process: Process) {
            (self.control, self.process) = (control, process)
            control.onFailure = { [weak self] in self?.failures.append($0) }
        }

        func wait(line: Int = #line, _ condition: (EngineControl) -> Bool) async throws {
            try await until("line \(line): input is \(control.input)") { condition(control) }
        }

        func finish() {
            control.detach()
            if process.isRunning { process.terminate() }
        }
    }

    static func make() -> EngineControl {
        EngineControl(defaults: VolatileDefaults())
    }

    static func probe(_ control: EngineControl, _ path: String) async throws {
        if control.check(binary: path) != nil { return }
        try await until("no answer from \(path)", within: .seconds(8)) { control.check(binary: path) != nil }
    }

    static func process(_ path: String) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["stream"]
        return process
    }

    static func launch(_ name: String, body: String, setup: (EngineControl) -> Void = { _ in }) async throws -> Running {
        let control = make()
        setup(control)
        let path = try script(name, help: help, body: body)
        try await probe(control, path)
        precondition(control.prepare(binary: path, resume: {}) == .ready)
        let process = process(path)
        let output = Pipe()
        process.standardOutput = output
        output.fileHandleForReading.readabilityHandler = { [weak control] handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            Task { @MainActor in control?.receive(data) }
        }
        control.configure(process)
        precondition(process.arguments == ["stream", "--control-stdin"])
        let running = Running(control, process)
        try process.run()
        control.started(process)
        return running
    }
}

/// Settings that never reach the disk.
private final class VolatileDefaults: UserDefaults {
    private var values: [String: Bool] = [:]
    override func bool(forKey key: String) -> Bool { values[key] ?? false }
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
}

@MainActor
private func until(_ message: String, within limit: Duration = .seconds(5), _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: limit)
    while !condition() {
        guard ContinuousClock.now < deadline else { fatalError(message) }
        try await Task.sleep(for: .milliseconds(10))
    }
}
