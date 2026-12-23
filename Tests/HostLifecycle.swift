// Run with Scripts/test-host-lifecycle.sh.
import Foundation

private struct Failure: Error, CustomStringConvertible { let description: String }

/// Prints what the test writes to `say` and ends on SIGTERM, unless `stubborn`
/// exists. One line in `starts` per launch. It also ends when its own file is
/// gone, so the test never has to signal a process id it only read from a file.
private let engine = """
#!/bin/bash
[[ "$*" == *--help* ]] && { echo "  --fps <FPS>"; exit; }
dir=$(dirname "$0")
[[ -e "$dir/stubborn" ]] && trap '' TERM INT
echo "$$" >> "$dir/starts"
echo "  pixel listen   : 0.0.0.0:9000"
echo "  pen   listen   : 0.0.0.0:9001"
while [[ -e "$0" ]]; do
    if [[ -e "$dir/say" ]]; then mv "$dir/say" "$dir/said"; cat "$dir/said"; rm "$dir/said"; fi
    sleep 0.02
done
"""

/// The real host's checks, with this test's stand-ins for ports and Keychain.
@MainActor
private final class Rehearsal: LostDeviceSystem {
    let manager: HostManager
    var order: [String] = []
    init(_ manager: HostManager) { self.manager = manager }
    func holdSharing() { order.append("hold"); manager.holdSharing() }
    func closeCompanion() { order.append("link"); manager.closeCompanion() }
    func revokePairings() { order.append("key") }
    func stopEngine() { order.append("engine"); manager.stopEngine() }
    var engineGone: Bool { manager.engineGone }
    var companionClosed: Bool { !manager.companion.isListening }
    var streamPortsFree: Bool { true }
    var pairingKey: KeyPresence { .absent }
}

@main @MainActor
struct HostLifecycle {
    static let work = URL(fileURLWithPath: CommandLine.arguments[1])
    static var binary: String { work.appendingPathComponent("engine").path }

    static func check(_ condition: Bool, _ message: String, line: Int = #line) throws {
        if !condition { throw Failure(description: "line \(line): \(message)") }
    }

    static func wait(_ message: String, _ timeout: Duration = .seconds(4), line: Int = #line,
                     until condition: () -> Bool) async throws {
        let end = ContinuousClock.now.advanced(by: timeout)
        while !condition() {
            if ContinuousClock.now > end { throw Failure(description: "line \(line): timeout awaiting \(message)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    static func say(_ data: Data) throws {
        let draft = work.appendingPathComponent("draft")
        let say = work.appendingPathComponent("say")
        // On a busy machine the stand-in may not have read the last one yet.
        for _ in 0..<400 where FileManager.default.fileExists(atPath: say.path) { usleep(10_000) }
        try data.write(to: draft)
        try FileManager.default.moveItem(at: draft, to: say)
    }
    static func say(_ lines: String...) throws { try say(Data((lines.joined(separator: "\n") + "\n").utf8)) }
    static var starts: [pid_t] {
        ((try? String(contentsOf: work.appendingPathComponent("starts"), encoding: .utf8)) ?? "")
            .split(separator: "\n").compactMap { pid_t($0) }
    }
    static func alive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }
    static func manager() -> HostManager {
        let manager = HostManager()
        manager.engineOverride = binary
        return manager
    }

    static func connected(_ viewers: Int) -> String {
        "2026-12-16T06:34:07.240177Z  INFO flux_host: pixel client connected — starting encoder remote=192.0.2.7:50651 viewers=\(viewers)"
    }
    static func inside(_ id: Int, _ text: String) -> String {
        "2026-12-16T06:34:07.672773Z  INFO viewer{id=\(id)}: flux_stream::mac: \(text)"
    }
    static let closed = "pixel connection closed — ending session"
    static let stats = #"2026-12-22T03:06:20.447678Z  INFO flux_host: stream stats (last 5s) fps=50 mbps="12.3" total_frames=40917"#

    static func main() async {
        do {
            // A mistake here would write to the real log and settings.
            try check(HostManager.logFileURL.path.contains("/\(work.lastPathComponent)/home/"),
                      "not isolated: \(HostManager.logFileURL.path)")
            try engine.write(toFile: binary, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary)
            try await status()
            try await viewerPreset()
            try await deadline()
            try await lostDevice()
            try await leftover()
            print("Host lifecycle passed (viewer status, viewer preset, end time, lost device, leftover engine)")
        } catch {
            try? FileManager.default.removeItem(atPath: binary)
            print("Host lifecycle failed: \(error)")
            exit(1)
        }
    }

    static func status() async throws {
        let sut = manager()
        var lines: [String] = []
        sut.onEngineLine = { lines.append($0) }
        sut.isRunning = true
        try await wait("ports") { sut.livePixelPort == 9000 && sut.livePenPort == 9001 }
        try check(sut.statusMessage == "Listening" && sut.viewers.count == .none, sut.statusMessage)

        try say(connected(1), inside(1, "effective stream settings fps=30 bitrate_kbps=30000 max_dimension_px=1920"), stats)
        try await wait("first viewer") { sut.bitrateMbps == 12.3 }
        try check(sut.statusMessage == "Client connected" && sut.viewers.count == .connected(1) && sut.currentFps == 50
                  && sut.bitrateKbps == 30_000, "connected state")
        try await wait("sharing row") { sut.sharing.state.rows == [.screen, .unverified] }

        // Stop between the bytes of the em dash in the end line.
        let end = Data((inside(1, closed) + "\n").utf8)
        let cut = end.firstIndex(of: 0xE2)! + 1
        try say(end.prefix(cut))
        try await Task.sleep(for: .milliseconds(200))
        try check(sut.viewers.count == .connected(1), "acted on half a line")
        try say(end.dropFirst(cut))
        try await wait("disconnect") { sut.viewers.count == .none }
        try check(sut.statusMessage == "Client disconnected" && sut.currentFps == 0 && sut.bitrateMbps == 0, "stale badge")
        try check(lines.last == inside(1, closed), "line hook")
        try say(stats)
        try await wait("late stats") { lines.last == stats }
        try check(sut.currentFps == 0, "stats after the last viewer left")

        try say(connected(1), inside(2, "sent Welcome datagram"), connected(2), inside(3, "sent Welcome datagram"))
        try await wait("two viewers") { sut.viewers.count == .connected(2) }
        try say(inside(2, closed))
        try await wait("one left") { sut.viewers.count == .connected(1) }
        try check(sut.statusMessage == "Client connected", "one viewer's end hid the other")

        // A settings restart is the same session. The old engine must go.
        let first = starts[0]
        sut.fps = 60
        try await wait("restart") { starts.count == 2 && !alive(first) }
        try await wait("restarted") { sut.livePixelPort == 9000 && sut.viewers.count == .none }
        try check(sut.sharing.log.last?.items == [.screen: .open] && sut.sharing.log.last?.endedAt == nil, "session record")

        // Off and on again: the second engine waits for the first one's ports.
        let second = starts[1]
        sut.isRunning = false
        sut.isRunning = true
        try check(starts.count == 2 && sut.statusMessage == "Starting…", "two engines at once")
        try await wait("deferred start") { starts.count == 3 && !alive(second) && sut.livePixelPort == 9000 }

        // The same with a viewer on the first run and none on the second. The
        // ended session must not be blamed on the engine that replaced it.
        for (index, gap) in [0, 100].enumerated() {
            try say(connected(1))
            try await wait("viewer before a quick restart") { sut.sharing.log.last?.items == [.screen: .open] }
            let old = starts.last!
            sut.isRunning = false
            if gap > 0 { try await Task.sleep(for: .milliseconds(gap)) }
            sut.isRunning = true
            try await wait("quick restart") { starts.count == 4 + index && !alive(old) && sut.livePixelPort == 9000 }
            try check(sut.sharing.log.last?.items == [.screen: .normal] && sut.sharing.log.last?.endedAt != nil,
                      "\(gap) ms: \(String(describing: sut.sharing.log.last))")
        }
        try await Task.sleep(for: .milliseconds(5_300)) // Longer than it keeps checking.
        try check(sut.sharing.log.last?.items == [.screen: .normal], "a warning after a quick restart")

        // An engine that ignores SIGTERM and SIGINT.
        try Data().write(to: work.appendingPathComponent("stubborn"))
        sut.isRunning = false
        try await wait("stop") { sut.engineStopped }
        sut.isRunning = true
        try await wait("stubborn start") { starts.count == 6 && sut.livePixelPort == 9000 }
        try say(connected(1))
        try await wait("viewer") { sut.viewers.count == .connected(1) }
        try await Task.sleep(for: .milliseconds(50))
        let stopping = ContinuousClock.now
        sut.sharing.stop(.screen)
        try await wait("stopping row") { sut.sharing.state.rows == [.screen] && sut.sharing.state.stopping }
        try await wait("SIGKILL") { sut.engineStopped }
        try check(stopping.duration(to: .now) < .seconds(3) && !alive(starts[5]), "engine survived")
        try await wait("summary") { sut.sharing.log.last?.items == [.screen: .normal] }
        try check(sut.sharing.log.last?.endedAt != nil && sut.sharing.state.rows.isEmpty, "last session")

        // Stop, then on again while that engine is still exiting. The stop
        // belongs to the old run.
        sut.isRunning = true
        try await wait("next start") { starts.count == 7 && sut.livePixelPort == 9000 }
        sut.sharing.stop(.screen)
        try await wait("stopping") { sut.sharing.state.stopping && sut.sharing.stops.phase(.screen) == .stopping }
        try await Task.sleep(for: .milliseconds(700))
        try check(alive(starts[6]), "the old engine was meant to be exiting still")
        sut.isRunning = true
        try await wait("new run") { !sut.sharing.state.stopping }
        try check(sut.sharing.stops.phase(.screen) == .none, "the new run took over the old stop")
        try await wait("start after it") { starts.count == 8 && !alive(starts[6]) && sut.livePixelPort == 9000 }
        try say(connected(1))
        try await wait("its viewer") { sut.sharing.state.viewers == .connected(1) }
        try await Task.sleep(for: SharingStops.patience + .milliseconds(200))
        try check(sut.sharing.stops.phase(.screen) == .none, "a healthy stream says it couldn't stop")
        // Its own Stop still counts from when it was pressed.
        sut.sharing.stop(.screen)
        try await wait("own stop") { sut.sharing.state.stopping }
        try check(sut.sharing.stops.phase(.screen) == .stopping, "own stop")
        try await wait("own stop done") { sut.engineStopped && sut.sharing.stops.phase(.screen) == .none }
        try await wait("own summary") { sut.sharing.log.last?.items == [.screen: .normal] }
        try FileManager.default.removeItem(at: work.appendingPathComponent("stubborn"))
    }

    /// The engine reports a viewer's preset like a settings change. The Mac
    /// must not take it for its own, see docs/specs/F17.md.
    static func viewerPreset() async throws {
        func saved() -> [Int] { ["host.fps", "host.maxDimension"].map { UserDefaults.standard.integer(forKey: $0) } }
        func report(_ fps: Int, _ edge: Int) -> String {
            inside(1, "effective stream settings fps=\(fps) bitrate_kbps=5000 max_dimension_px=\(edge)")
        }
        let before = starts.count, sut = manager()
        var lines: [String] = []
        sut.onEngineLine = { lines.append($0) }
        sut.isRunning = true
        try await wait("preset engine") { starts.count == before + 1 && sut.livePixelPort == 9000 }
        try say(connected(1), report(60, 2560))
        try await wait("a change by hand") { saved() == [60, 2560] && sut.fps == 60 && sut.maxDimension == 2560 }

        guard let feature = sut.companion.feature(StreamPriorityFeature.self) else { throw Failure(description: "not registered") }
        feature.receive(try JSONEncoder().encode(StreamPriorityMessage(active: true, fps: 60, maxDimension: 1280)))
        try say(report(60, 1280), stats)
        try await wait("the preset's report") { lines.last == stats }
        try check(saved() == [60, 2560] && sut.fps == 60 && sut.maxDimension == 2560, "the preset was saved: \(saved())")
        // Another viewer's own change still counts.
        try say(report(30, 1920))
        try await wait("another viewer's change") { saved() == [30, 1920] && sut.maxDimension == 1920 }
        try check(starts.count == before + 1, "a report restarted the engine")
        sut.isRunning = false
        try await wait("preset engine end") { sut.engineStopped && sut.sharing.log.last?.endedAt != nil }
        // The menu's model may still read the manager for a moment.
        try await Task.sleep(for: SharingStops.patience)
    }

    static func deadline() async throws {
        UserDefaults.standard.set(30, forKey: "host.sharingLimitMinutes")
        let before = starts.count
        let sut = manager()
        // An earlier run left two seconds.
        UserDefaults.standard.set(try JSONEncoder().encode(SharingDeadline(after: 2, clock: .system)), forKey: SharingDeadline.key)
        let resumed = manager()
        let start = ContinuousClock.now
        resumed.autostart()
        try check(resumed.isRunning && (resumed.period.remaining ?? 99) <= 2, "resumed with a new period")
        try await Task.sleep(for: .milliseconds(1600))
        resumed.fps = resumed.fps == 30 ? 60 : 30 // Queues a restart 0.4 s before the end.
        try await wait("end") { !resumed.isRunning }
        let took = start.duration(to: .now)
        // On a busy Mac the queued restart can still run before the end.
        let started = starts.count
        try check(took >= .milliseconds(1900) && took < .seconds(3), "ended after \(took)")
        try await wait("engine exit") { resumed.engineStopped }
        try await Task.sleep(for: .seconds(2))
        try check(started > before && starts.count == started && resumed.period.endedAt != nil, "started again after the end")

        let relaunched = manager()
        relaunched.autostart()
        try check(!relaunched.isRunning && relaunched.statusMessage == "Sharing stays off because its end time passed.",
                  relaunched.statusMessage)
        relaunched.isRunning = true
        try check((relaunched.period.remaining ?? 0) > 1790, "the owner's start is a full period")
        relaunched.isRunning = false
        try await wait("stop") { relaunched.engineStopped }
        UserDefaults.standard.removeObject(forKey: "host.sharingLimitMinutes")
        _ = sut
    }

    static func lostDevice() async throws {
        let sut = manager()
        try Data().write(to: work.appendingPathComponent("stubborn"))
        sut.isRunning = true
        let count = starts.count
        try await wait("start") { sut.livePixelPort == 9000 }
        sut.fps = sut.fps == 30 ? 60 : 30 // A pending restart must not bring it back.
        let system = Rehearsal(sut)
        let procedure = LostDevice(system: system)
        let start = ContinuousClock.now
        async let one: Void = procedure.run()
        async let two: Void = procedure.run()
        _ = await (one, two)
        try check(system.order == ["hold", "link", "key", "engine"], "\(system.order)")
        guard case .done(let result) = procedure.phase else { throw Failure(description: "no result") }
        try check(result.finished && start.duration(to: .now) < .seconds(5) && !alive(starts.last!), "\(result)")
        try FileManager.default.removeItem(at: work.appendingPathComponent("stubborn"))

        let relaunched = manager()
        relaunched.autostart()
        HostControl.handle(URL(string: "fastport-host://stream/on")!, host: relaunched)
        HostControl.handle(URL(string: "fastport-host://stream/toggle")!, host: relaunched)
        relaunched.isRunning = true
        try await Task.sleep(for: .seconds(2))
        try check(!relaunched.isRunning && relaunched.onHold && starts.count <= count + 1, "started on hold")
        let settled = starts.count
        let log = try String(contentsOf: HostControl.logFileURL, encoding: .utf8)
        try check(log.components(separatedBy: "error sharing is on hold after a lost device").count == 3, log)
        relaunched.releaseHold()
        relaunched.isRunning = true
        try await wait("owner's start") { starts.count == settled + 1 && relaunched.livePixelPort == 9000 }
        relaunched.isRunning = false
        try await wait("stop") { relaunched.engineStopped }
    }

    /// The host crashed: its engine now belongs to launchd.
    static func orphan() async throws -> pid_t {
        let count = starts.count
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "'\(binary)' >/dev/null 2>&1 &"]
        try shell.run()
        shell.waitUntilExit()
        try await wait("orphan") { starts.count == count + 1 && EngineRecord(pid: starts.last!)?.isOrphan == true }
        return starts.last!
    }

    static func leftover() async throws {
        let pid = try await orphan()
        let record = try JSONEncoder().encode(EngineRecord(pid: pid)!)
        // The same process id with another start time is somebody else.
        var other = try JSONSerialization.jsonObject(with: record) as! [String: Any]
        other["started"] = (other["started"] as! UInt64) - 1
        UserDefaults.standard.set(try JSONSerialization.data(withJSONObject: other), forKey: EngineRecord.key)
        try check(manager().leftover == nil, "adopted a stranger")
        try await Task.sleep(for: .milliseconds(200))
        try check(alive(pid), "killed a stranger")

        UserDefaults.standard.set(record, forKey: EngineRecord.key)
        UserDefaults.standard.set(Data(#"{"items":{"screen":"open","microphone":"open","clipboard":"open"}}"#.utf8),
                                  forKey: LastSharing.key)
        let sut = manager()
        try check(sut.leftover != nil && !sut.engineStopped, "missed the leftover engine")
        try check(sut.sharing.log.unexpected && sut.sharing.log.last?.items[.clipboard] == .normal, "crash record")
        // Stream switched on meanwhile waits for the ports.
        let count = starts.count
        sut.isRunning = true
        try check(starts.count == count, "two engines at once")
        try await wait("leftover end") { sut.leftover == nil && !alive(pid) }
        try await wait("own engine") { starts.count == count + 1 && sut.livePixelPort == 9000 }
        // The engine of a host that still runs is not a leftover.
        try check(manager().leftover == nil, "took over a running host's engine")
        sut.isRunning = false
        try await wait("stop") { sut.engineStopped }
        try check(UserDefaults.standard.data(forKey: EngineRecord.key) == nil, "record outlived the engine")
    }
}
