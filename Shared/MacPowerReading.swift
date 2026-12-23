import Foundation

/// Power state as the Mac reports it. `battery` is nil on a Mac without one.
struct MacPower: Codable, Equatable, Sendable {
    static let feature = "mac.power"
    var battery: Int?
    var charging = false
    var adapter = false

    var valid: Bool { battery.map { (0...100).contains($0) } ?? true }
}

/// Viewer to Mac. Nothing is reported until a viewer asks.
struct MacPowerRequest: Codable, Equatable, Sendable {
    var report: Bool
}

/// The last state this viewer received, stamped with its own clock.
struct MacPowerReading: Codable, Equatable, Sendable {
    enum Age: Equatable { case current, lastSeen, expired }

    static let staleAfter: TimeInterval = 30 * 60
    static let expiresAfter: TimeInterval = 24 * 60 * 60

    let power: MacPower
    let date: Date

    /// A widget is a snapshot, so the caller always shows `date` too.
    func age(at now: Date) -> Age {
        let elapsed = now.timeIntervalSince(date)
        guard power.valid, elapsed >= -60, elapsed < Self.expiresAfter else { return .expired }
        return elapsed < Self.staleAfter ? .current : .lastSeen
    }

    /// When what a widget says about this reading changes by itself.
    func changes(after now: Date) -> [Date] {
        [Self.staleAfter, Self.expiresAfter].map { date.addingTimeInterval($0) }.filter { $0 > now }
    }
}

/// One file in a folder the app and its widget share. The Mac's name and
/// address are never stored with it.
struct MacPowerStore {
    static let widget = "FastPort.QuickLaunch"

    /// nil until the app and its widget are signed with this App Group.
    static var shared: MacPowerStore? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.joshiee.fastport")
            .map(MacPowerStore.init)
    }

    let folder: URL
    private var file: URL { folder.appendingPathComponent("mac-power.json") }

    func write(_ reading: MacPowerReading) throws {
        guard reading.power.valid else { return clear() }
        var options: Data.WritingOptions = .atomic
        #if os(iOS)
        // Unreadable while the device is locked, for the widget as well.
        options.insert(.completeFileProtection)
        #endif
        try JSONEncoder().encode(reading).write(to: file, options: options)
    }

    func read(now: Date = .now) -> MacPowerReading? {
        guard let data = try? Data(contentsOf: file),
              let reading = try? JSONDecoder().decode(MacPowerReading.self, from: data),
              reading.age(at: now) != .expired else { return nil }
        return reading
    }

    /// There is a reading, but not while the device is locked.
    var locked: Bool {
        FileManager.default.fileExists(atPath: file.path) && (try? Data(contentsOf: file)) == nil
    }

    func clear() { try? FileManager.default.removeItem(at: file) }
}
