import Foundation
import IOKit.ps

@MainActor
private final class Bench {
    var level = 90
    var changed: (@MainActor () -> Void)?
    var observers = 0
    var sent: [MacPower] = []
}

@main
enum MacPowerTests {
    static func battery(_ now: Any?, of full: Any? = 100, charging: Bool, adapter: Bool) -> [String: Any] {
        var source: [String: Any] = [kIOPSTypeKey: kIOPSInternalBatteryType, kIOPSIsChargingKey: charging,
                                     kIOPSPowerSourceStateKey: adapter ? kIOPSACPowerValue : kIOPSBatteryPowerValue]
        source[kIOPSCurrentCapacityKey] = now
        source[kIOPSMaxCapacityKey] = full
        return source
    }

    static func freshness() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("power.\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = MacPowerStore(folder: folder), start = Date(timeIntervalSince1970: 1_800_000_000)
        let reading = MacPowerReading(power: MacPower(battery: 64, charging: true, adapter: true), date: start)
        for (seconds, age) in [(0, .current), (1799, .current), (1800, .lastSeen), (86_399, .lastSeen), (86_400, .expired),
                               (-60, .current), (-61, .expired)] as [(Double, MacPowerReading.Age)] {
            precondition(reading.age(at: start.addingTimeInterval(seconds)) == age, "\(seconds)")
        }
        precondition(store.read(now: start) == nil)
        try store.write(reading)
        precondition(store.read(now: start) == reading && store.read(now: start.addingTimeInterval(86_400)) == nil)
        for percent in [-1, 101] {
            try store.write(reading)
            try store.write(MacPowerReading(power: MacPower(battery: percent), date: start))
            precondition(store.read(now: start) == nil)
        }
        let file = folder.appendingPathComponent("mac-power.json")
        try Data("{\"power\":{\"battery\":300,\"charging\":false,\"adapter\":false},\"date\":\(start.timeIntervalSinceReferenceDate)}".utf8).write(to: file)
        precondition(store.read(now: start) == nil)
        try Data("not json".utf8).write(to: file)
        precondition(store.read(now: start) == nil)
        try store.write(reading)
        store.clear()
        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        precondition(left.isEmpty)
    }

    @MainActor static func reporting() async throws {
        precondition(HostPower.power(from: []) == MacPower(battery: nil, charging: false, adapter: true))
        precondition(HostPower.power(from: [["Type": "UPS"]]).battery == nil)
        precondition(HostPower.power(from: [battery(64, charging: true, adapter: true)]) == MacPower(battery: 64, charging: true, adapter: true))
        precondition(HostPower.power(from: [battery(3000, of: 4000, charging: false, adapter: false)]) == MacPower(battery: 75))
        precondition(HostPower.power(from: [battery(100, charging: false, adapter: true)]) == MacPower(battery: 100, charging: false, adapter: true))
        precondition(HostPower.power(from: [battery(nil, charging: false, adapter: false)]).battery == nil)
        precondition(HostPower.power(from: [battery(5, of: 0, charging: false, adapter: false)]).battery == nil)

        let mac = Bench()
        let host = HostPower(read: { [battery(mac.level, charging: false, adapter: false)] }, observe: { handler in
            mac.observers += 1
            mac.changed = handler
            return { MainActor.assumeIsolated { mac.observers -= 1 } }
        }, interval: .milliseconds(400))
        let ask = try JSONEncoder().encode(MacPowerRequest(report: true))

        // Nothing is read or reported until an attached viewer asks.
        host.receive(ask)
        precondition(mac.observers == 0)
        host.attach { mac.sent.append($0) }
        precondition(mac.observers == 0 && mac.sent.isEmpty)
        host.receive(Data("junk".utf8))
        precondition(mac.observers == 0 && mac.sent.isEmpty)
        host.receive(ask)
        host.receive(ask)
        precondition(mac.observers == 1 && mac.sent.map(\.battery) == [90])
        // 100 changes inside one interval become one later message.
        for step in 0..<100 { mac.level = 89 - step / 2; mac.changed?() }
        precondition(mac.sent.count == 1)
        try await Task.sleep(for: .milliseconds(700))
        precondition(mac.sent.map(\.battery) == [90, 40])
        mac.changed?()
        precondition(mac.sent.count == 2)
        // Turning it off, or losing the viewer, also drops a pending report.
        mac.level = 10
        mac.changed?()
        host.receive(try JSONEncoder().encode(MacPowerRequest(report: false)))
        precondition(mac.observers == 0)
        host.receive(ask)
        precondition(mac.observers == 1 && mac.sent.last?.battery == 10)
        mac.level = 5
        mac.changed?()
        host.detached()
        try await Task.sleep(for: .milliseconds(600))
        precondition(mac.observers == 0 && mac.sent.last?.battery == 10)
        host.receive(ask)
        precondition(mac.observers == 0)

        // The real sources are readable, and observing them can be undone.
        precondition(HostPower.power(from: HostPower.sources()).valid)
        let stop = HostPower.changes {}
        precondition(stop != nil)
        stop?()
    }

    static func main() async throws {
        try freshness()
        try await reporting()
        print("Freshness limits, damaged files, power sources, opt-in and one report per interval passed")
    }
}
