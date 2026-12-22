import Darwin
import Foundation

/// Ending flux-host, whether this app launched it or an earlier run did.
enum EngineProcess {
    static let grace: TimeInterval = 2

    /// SIGTERM, then SIGKILL. `Process.interrupt()` sends SIGINT, which a stuck
    /// engine can ignore just as well.
    static func end(_ process: Process, grace: TimeInterval = grace) {
        guard process.isRunning else { return }
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + grace) {
            // Still running means not reaped, so the id can't have been reused.
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    /// For an engine this app didn't launch. Returns whether it is gone.
    static func end(_ record: EngineRecord, grace: TimeInterval = grace) async -> Bool {
        for signal in [SIGTERM, SIGKILL] {
            guard record.isRunning else { return true }
            kill(record.pid, signal)
            let deadline = ContinuousClock.now.advanced(by: .seconds(grace))
            while record.isRunning, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        return !record.isRunning
    }
}

/// Enough to recognize our engine after the host crashed. Process ids are
/// reused, so the start time and executable have to match as well.
struct EngineRecord: Codable, Equatable, Sendable {
    static let key = "host.engine.v1"
    let pid: pid_t
    let started: UInt64
    let path: String

    init?(pid: pid_t) {
        guard let info = Self.info(pid) else { return nil }
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        self.pid = pid
        started = info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
        path = String(decoding: buffer.prefix(Int(length)), as: UTF8.self)
    }

    var isRunning: Bool { EngineRecord(pid: pid) == self }
    /// While its host runs, the engine belongs to that host, not to us.
    var isOrphan: Bool { Self.info(pid)?.pbi_ppid == 1 }

    private static func info(_ pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_status != SZOMB else { return nil }
        return info
    }
}
