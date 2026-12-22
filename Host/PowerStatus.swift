import Foundation
import IOKit.ps

/// Whether this Mac may be unavailable later. Read only, and never a reason to
/// fail a check.
enum PowerStatus {
    static func read() async -> RemoteCheckPower {
        let source = powerSource()
        let text = await Task.detached(priority: .utility) { pmset() }.value
        return RemoteCheckPower(onBattery: source.onBattery, percent: source.percent,
                                idleSleepMinutes: text.flatMap { idleSleep(in: $0, onBattery: source.onBattery) },
                                hasLid: source.hasBattery)
    }

    static func powerSource() -> (onBattery: Bool, percent: Int?, hasBattery: Bool) {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else {
            return (false, nil, false)
        }
        for item in list {
            guard let values = IOPSGetPowerSourceDescription(info, item)?.takeUnretainedValue() as? [String: Any],
                  values[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
            let onBattery = values[kIOPSPowerSourceStateKey] as? String == kIOPSBatteryPowerValue
            var percent: Int?
            if let current = values[kIOPSCurrentCapacityKey] as? Int,
               let maximum = values[kIOPSMaxCapacityKey] as? Int, maximum > 0 {
                percent = min(100, max(0, current * 100 / maximum))
            }
            return (onBattery, percent, true)
        }
        return (false, nil, false)
    }

    /// `pmset -g custom` prints one block per power source. The value in effect
    /// is the one for the source in use.
    static func idleSleep(in text: String, onBattery: Bool) -> Int? {
        let wanted = onBattery ? "Battery Power:" : "AC Power:"
        var inside = false
        for line in text.split(separator: "\n") {
            if line.first?.isWhitespace != true {
                inside = line.trimmingCharacters(in: .whitespaces) == wanted
                continue
            }
            let words = line.split(whereSeparator: \.isWhitespace)
            if inside, words.count >= 2, words[0] == "sleep", let minutes = Int(words[1]), minutes >= 0 { return minutes }
        }
        return nil
    }

    private static func pmset() -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["-g", "custom"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? String(data: data, encoding: .utf8) : nil
    }
}
