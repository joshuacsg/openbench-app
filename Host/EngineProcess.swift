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
}
