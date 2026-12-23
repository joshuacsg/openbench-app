// The private pipe to flux-host. It carries what must not travel on the
// command line, and the switches that must work without a restart.
import Combine
import Foundation

/// Tells the engine who may control this Mac and who may connect. It never
/// claims a protection the engine hasn't acknowledged, and stops an engine
/// that doesn't answer.
@MainActor
final class EngineControl: ObservableObject {
    struct Support: Equatable, Sendable {
        var inputGate = false
        var viewerAuth = false

        init(help: String) {
            inputGate = help.contains("--control-stdin")
            viewerAuth = inputGate && help.contains("viewer-auth")
        }
    }

    enum Input: Equatable { case idle, applying, blocked, allowed }
    enum Launch: Equatable { case checking, ready, refused(String) }

    private static let viewOnlyKey = "host.viewOnly"
    private static let pairedOnlyKey = "host.pairedOnly"
    private static let protectingKey = "host.pairedOnly.newPairing"

    /// Nil until the engine has been asked.
    @Published private(set) var support: Support?
    @Published private(set) var input: Input = .idle
    @Published var viewOnly: Bool {
        didSet {
            guard viewOnly != oldValue else { return }
            defaults.set(viewOnly, forKey: Self.viewOnlyKey)
            if engine != nil { sendInput() }
            onInputChange?(isBlocking)
        }
    }
    /// Applies when the engine starts, because it has to be in place before
    /// the first port opens.
    @Published var pairedOnly: Bool {
        didSet {
            guard pairedOnly != oldValue else { return }
            defaults.set(pairedOnly, forKey: Self.pairedOnlyKey)
            protecting = false // The owner has decided.
            if engine != nil { onRestartNeeded?() }
        }
    }
    /// A new pairing waits to hear whether this engine can keep others out.
    /// Saved, because the engine may not answer before the app quits.
    private var protecting: Bool {
        didSet { if protecting != oldValue { defaults.set(protecting, forKey: Self.protectingKey) } }
    }
    /// Whether an unpaired device really is kept out the next time Stream starts.
    var keepsOthersOut: Bool { pairedOnly && support?.viewerAuth == true }

    /// True from the moment the owner asks until the engine confirms input is
    /// allowed again.
    var isBlocking: Bool { viewOnly || releasing }
    private var releasing = false

    /// The derived key, never the pairing key. Nil when nothing is paired.
    var viewerKey: () -> Data? = { nil }
    var onInputChange: ((Bool) -> Void)?
    var onRestartNeeded: (() -> Void)?
    /// Stop streaming and show why.
    var onFailure: ((String) -> Void)?

    private struct Engine {
        let process: Process
        let pipe: FileHandle
        let requiresPairing: Bool
    }

    private struct Pending {
        let sequence: UInt64
        let input: Input?
        let failure: String
        let deadline: Task<Void, Never>
    }

    private let defaults: UserDefaults
    private var probed: (identity: String, support: Support, expires: ContinuousClock.Instant?)?
    private var probing: (identity: String, waiting: [() -> Void])?
    private var binary: String?
    private var pipe: Pipe?
    private var engine: Engine?
    private var pending: [Pending] = []
    private var partial = Data()
    /// Not 1: text in the engine's log can come from a viewer, and must not
    /// be able to guess an acknowledgement.
    private var sequence = UInt64.random(in: 1...(1 << 40))

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        viewOnly = defaults.bool(forKey: Self.viewOnlyKey)
        pairedOnly = defaults.bool(forKey: Self.pairedOnlyKey)
        protecting = defaults.bool(forKey: Self.protectingKey)
    }

    /// A new pairing starts with `pairedOnly` on, if the engine can enforce it.
    /// Without an answer from the engine yet, that is settled when one arrives.
    func protectNewPairing() {
        protecting = true
        settleNewPairing()
        // Ask again now. Stream may start while a failed answer still counts.
        guard protecting, probing == nil, let binary else { return }
        probed = nil
        check(binary: binary)
    }

    private func settleNewPairing() {
        // An answer that expires is no answer, only a pause before asking again.
        guard protecting, let probed, probed.expires == nil else { return }
        protecting = false
        if probed.support.viewerAuth { pairedOnly = true }
    }

    // MARK: - Launch

    /// Whether this engine can run with the saved switches. `resume` is called
    /// once if the answer has to wait for the engine's help text.
    func prepare(binary: String, resume: @escaping () -> Void) -> Launch {
        guard let support = check(binary: binary, then: resume) else { return .checking }
        // A failed probe isn't evidence of a legacy engine. Give a new
        // pairing its safe default before starting any stream.
        if protecting {
            return .refused(String(localized: "The streaming engine didn’t respond. Stream was stopped."))
        }
        if viewOnly, !support.inputGate {
            return .refused(String(localized: "View only is on, but this engine can’t enforce it. Stream is off."))
        }
        if pairedOnly {
            guard support.viewerAuth else {
                return .refused(String(localized: "Only paired viewers can connect is on, but this engine can’t enforce it. Stream is off."))
            }
            guard viewerKey() != nil else {
                return .refused(String(localized: "Pair a viewer first, or turn off Only paired viewers can connect."))
            }
        }
        return .ready
    }

    /// Cached by path and modification date, so replacing the binary asks again.
    /// No answer is trusted for a moment only: macOS can hold up the first
    /// launch of a new binary for seconds.
    @discardableResult
    func check(binary: String, then done: @escaping () -> Void = {}) -> Support? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: (binary as NSString).resolvingSymlinksInPath)
        let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let identity = "\(binary)|\(modified)|\(attributes?[.size] ?? 0)"
        self.binary = binary
        if let probed, probed.identity == identity, probed.expires.map({ $0 > .now }) ?? true { return probed.support }
        if probing?.identity == identity {
            probing?.waiting.append(done)
            return nil
        }
        probing = (identity, [done])
        Task { [weak self] in
            let help = await Self.help(of: binary)
            let found = Support(help: help ?? "")
            guard let self, self.probing?.identity == identity, let waiting = self.probing?.waiting else { return }
            self.probing = nil
            self.probed = (identity, found, help == nil ? .now.advanced(by: .seconds(10)) : nil)
            self.support = found
            self.settleNewPairing() // Before a waiting launch reads the switch.
            waiting.forEach { $0() }
        }
        return nil
    }

    /// Nil if the engine didn't answer.
    private nonisolated static func help(of binary: String) async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                let output = Pipe()
                process.executableURL = URL(fileURLWithPath: binary)
                process.arguments = ["stream", "--help"]
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                guard (try? process.run()) != nil else { continuation.resume(returning: nil); return }
                // Still running means not reaped, so the id can't have been reused.
                let limit = DispatchWorkItem { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
                DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: limit)
                let text = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                limit.cancel()
                let finished = process.terminationReason == .exit && process.terminationStatus == 0
                continuation.resume(returning: finished ? String(decoding: text, as: UTF8.self) : nil)
            }
        }
    }

    /// Call before `run()`. Adds the control pipe when the engine takes one.
    func configure(_ process: Process) {
        pipe = nil
        guard probed?.support.inputGate == true else { return }
        let pipe = Pipe()
        let writer = pipe.fileHandleForWriting.fileDescriptor
        // An engine that has exited must not take this app down with it.
        _ = fcntl(writer, F_SETNOSIGPIPE, 1)
        _ = fcntl(writer, F_SETFL, O_NONBLOCK)
        process.standardInput = pipe
        process.arguments = (process.arguments ?? []) + ["--control-stdin"]
        self.pipe = pipe
    }

    /// Call after `run()`. The engine opens no port until it has read this.
    @discardableResult
    func started(_ process: Process) -> Bool {
        guard let pipe else { return true } // A legacy engine already checked by prepare.
        self.pipe = nil
        try? pipe.fileHandleForReading.close()
        partial = Data()
        engine = Engine(process: process, pipe: pipe.fileHandleForWriting, requiresPairing: pairedOnly)
        var line = ["input": viewOnly ? "blocked" : "allowed"] as [String: Any]
        if pairedOnly {
            guard let key = viewerKey() else {
                fail(String(localized: "Pair a viewer first, or turn off Only paired viewers can connect."))
                return false
            }
            line["auth"] = ["mode": "required", "key": key.base64EncodedString()]
        }
        input = .applying
        // Nothing is exposed yet, so allow for a slow first launch.
        send(line, setting: viewOnly ? .blocked : .allowed, within: .seconds(5),
             failure: String(localized: "The streaming engine didn’t respond. Stream was stopped."))
        onInputChange?(isBlocking)
        return engine != nil
    }

    /// The process is going away or gone. Closing the pipe also blocks input
    /// in an engine that is slow to exit.
    func detach(_ process: Process? = nil) {
        guard let engine, process == nil || process === engine.process else { return }
        self.engine = nil
        try? engine.pipe.close()
        pending.forEach { $0.deadline.cancel() }
        pending = []
        partial = Data()
        releasing = false
        input = .idle
        onInputChange?(isBlocking)
    }

    // MARK: - Commands

    private func sendInput() {
        input = .applying
        releasing = !viewOnly
        send(["input": viewOnly ? "blocked" : "allowed"], setting: viewOnly ? .blocked : .allowed, within: .seconds(1),
             failure: viewOnly ? String(localized: "Couldn’t block input. Stream was stopped.")
                               : String(localized: "The streaming engine didn’t respond. Stream was stopped."))
    }

    /// Close every authenticated connection. The key is no longer valid.
    func revoke() {
        protecting = false
        guard engine?.requiresPairing == true else { return }
        send(["auth": ["revoke": true]], setting: nil, within: .seconds(1),
             failure: String(localized: "The streaming engine didn’t respond. Stream was stopped."))
    }

    private func send(_ command: [String: Any], setting: Input?, within limit: Duration, failure: String) {
        guard let engine else { return }
        sequence += 1
        let sequence = sequence
        var command = command
        command["seq"] = sequence
        // Only the newest input setting matters.
        if setting != nil {
            pending.removeAll { item in
                if item.input != nil { item.deadline.cancel() }
                return item.input != nil
            }
        }
        guard var line = try? JSONSerialization.data(withJSONObject: command) else { return fail(failure) }
        line.append(0x0A)
        pending.append(Pending(sequence: sequence, input: setting, failure: failure, deadline: Task { [weak self] in
            do { try await Task.sleep(for: limit) } catch { return }
            self?.fail(failure)
        }))
        do { try engine.pipe.write(contentsOf: line) } catch {
            // An engine that already exited reports itself. Anything else is a
            // setting it never heard.
            if engine.process.isRunning { fail(failure) }
        }
    }

    private func fail(_ message: String) {
        guard let process = engine?.process else { return }
        detach()
        // It isn't answering, so don't rely on a polite request.
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        onFailure?(message)
    }

    // MARK: - Acknowledgements

    /// Raw engine output. A line can arrive in pieces.
    func receive(_ data: Data) {
        guard engine != nil else { return }
        partial.append(data)
        while let end = partial.firstIndex(of: 0x0A) {
            acknowledge(String(decoding: partial[partial.startIndex..<end], as: UTF8.self))
            partial = Data(partial[partial.index(after: end)...])
        }
        // Log lines are short. Don't collect output that never ends a line.
        if partial.count > 64 * 1024 { partial = Data() }
    }

    private func acknowledge(_ line: String) {
        let words = line.split(separator: " ")
        guard words.count >= 4, words[0] == "control", words[1] == "ack", words[2].hasPrefix("seq="),
              let sequence = UInt64(words[2].dropFirst(4)),
              let index = pending.firstIndex(where: { $0.sequence == sequence }) else { return }
        let item = pending[index]
        if let setting = item.input {
            guard words.contains(setting == .blocked ? "input=blocked" : "input=allowed") else { return }
            item.deadline.cancel()
            pending.remove(at: index)
            input = setting
            releasing = false
            onInputChange?(isBlocking)
        } else {
            item.deadline.cancel()
            pending.remove(at: index)
        }
    }
}
