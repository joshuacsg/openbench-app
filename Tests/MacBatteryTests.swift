import Foundation

/// The viewer's half: who may be asked, what is kept and when it goes.
@main
@MainActor
enum MacBatteryTests {
    static func main() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("battery.\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let suite = "battery.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MacPowerStore(folder: folder)
        var clock = Date(timeIntervalSince1970: 1_800_000_000), protected = false, reloads = 0
        var asked: [String] = []
        var mac = MacBattery.Source(address: "10.0.0.5", name: "Studio")
        let studio = mac, laptop = MacBattery.Source(address: "10.0.0.6", name: "Laptop")
        func open(_ battery: MacBattery, _ next: MacBattery.Source) {
            mac = next
            battery.connect { asked.append("\(mac.name) \($0)") }
        }
        func viewer(_ store: MacPowerStore?) -> MacBattery {
            MacBattery(store: store, defaults: defaults, protected: { protected }, now: { clock }) { reloads += 1 }
        }
        func report(_ level: Int?) throws -> Data {
            try JSONEncoder().encode(MacPower(battery: level, charging: false, adapter: level == nil))
        }
        /// Whether the widget is asked to draw itself again.
        func leave(_ battery: MacBattery) -> Bool {
            let before = reloads
            battery.left()
            return reloads == before + 1
        }
        func kept() -> Int? { store.read(now: clock)?.power.battery }

        // Without shared storage, without the setting or without a Mac that can answer, nothing is asked.
        let none = viewer(nil)
        open(none, studio)
        none.update(mac, offered: true, wanted: true)
        let battery = viewer(store)
        open(battery, studio)
        battery.update(mac, offered: true, wanted: false)
        battery.update(mac, offered: false, wanted: true)
        battery.receive(try report(64))
        precondition(asked.isEmpty && kept() == nil && !leave(battery))

        // Asked once, and again after the link was away. The last reading stays meanwhile.
        battery.update(mac, offered: true, wanted: true)
        battery.update(mac, offered: true, wanted: true)
        battery.receive(try report(64))
        precondition(asked == ["Studio true"] && kept() == 64 && leave(battery) && !leave(battery))
        battery.receive(Data("junk".utf8))
        battery.receive(try report(101))
        precondition(kept() == 64 && !leave(battery))
        battery.receive(nil)
        battery.update(mac, offered: false, wanted: true)
        battery.receive(try report(10))
        precondition(asked == ["Studio true"] && kept() == 64)
        clock += 60
        battery.update(mac, offered: true, wanted: true)
        battery.receive(try report(nil))
        precondition(asked == ["Studio true", "Studio true"] && store.read(now: clock)?.power.adapter == true && leave(battery))

        // Another Mac without the setting leaves the reading alone. With it, it takes over.
        battery.disconnect()
        battery.receive(try report(1))
        precondition(!leave(battery))
        open(battery, laptop)
        battery.update(mac, offered: true, wanted: false)
        precondition(store.read(now: clock) != nil && asked.count == 2)
        battery.update(mac, offered: true, wanted: true)
        battery.receive(try report(30))
        precondition(kept() == 30)
        battery.forget(address: studio.address, name: studio.name)
        precondition(kept() == 30)

        // Off deletes at once and tells the Mac to stop.
        battery.update(mac, offered: true, wanted: false)
        precondition(asked.last == "Laptop false" && kept() == nil && leave(battery))
        battery.receive(try report(29))
        precondition(kept() == nil && !leave(battery))

        // The same Mac at another address is still that Mac.
        battery.update(mac, offered: true, wanted: true)
        battery.receive(try report(28))
        battery.update(.init(address: "100.64.0.6", name: laptop.name), offered: true, wanted: false)
        precondition(kept() == nil)

        // Forgetting by address or by name, also after a relaunch.
        for (address, name) in [(laptop.address, ""), ("elsewhere", laptop.name)] {
            battery.update(mac, offered: true, wanted: true)
            battery.receive(try report(28))
            precondition(kept() == 28)
            let relaunched = viewer(store)
            relaunched.forget(address: "elsewhere", name: "")
            precondition(kept() == 28)
            relaunched.forget(address: address, name: name)
            precondition(kept() == nil)
            battery.update(mac, offered: true, wanted: false)
        }

        // Viewer protection deletes, and nothing new is asked or written.
        battery.update(mac, offered: true, wanted: true)
        battery.receive(try report(27))
        protected = true
        battery.receive(try report(26))
        precondition(kept() == 27)
        battery.update(mac, offered: true, wanted: true)
        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        precondition(left.isEmpty && asked.last == "Laptop false" && defaults.data(forKey: MacBattery.sourceKey) == nil)
        let count = asked.count
        battery.update(mac, offered: true, wanted: true)
        precondition(asked.count == count)

        // Unreadable is not the same as absent: the widget looks again later.
        protected = false
        precondition(!store.locked)
        battery.update(mac, offered: true, wanted: true)
        battery.receive(try report(26))
        let file = folder.appendingPathComponent("mac-power.json").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file)
        precondition(store.locked && kept() == nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file)
        precondition(!store.locked && kept() == 26)

        // A widget changes its words by itself after 30 minutes and after a day.
        let reading = MacPowerReading(power: MacPower(battery: 5), date: clock)
        precondition(reading.changes(after: clock).map { $0.timeIntervalSince(clock) } == [1800, 86_400])
        precondition(reading.changes(after: clock + 1800).count == 1 && reading.changes(after: clock + 86_400).isEmpty)
        precondition(reading.changes(after: clock).map(reading.age) == [.lastSeen, .expired])
        print("One Mac's reading is asked for, kept, replaced and deleted as chosen")
    }
}
