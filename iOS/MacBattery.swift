import Combine
import Foundation

/// Keeps the Mac's last battery reading for the Home Screen widget. The widget
/// can't ask the Mac itself, so the viewer writes down what it hears while it
/// is connected and the setting is on for that Mac.
@MainActor
final class MacBattery {
    /// Whose reading is stored. It stays with the app, away from the reading.
    struct Source: Codable, Equatable {
        let address: String
        let name: String

        /// The same Mac can be reached at several addresses.
        func matches(_ address: String, _ name: String) -> Bool {
            self.address == address || (!name.isEmpty && self.name == name)
        }
    }

    static let sourceKey = "macBattery.source"

    /// nil without an App Group. Then there is nothing to offer.
    let store: MacPowerStore?
    private let defaults: UserDefaults
    private let protected: () -> Bool
    private let reload: () -> Void
    private let now: () -> Date
    private var mac: Source?
    private var ask: (Bool) -> Void = { _ in }
    private var asking = false
    private var changed = false

    init(store: MacPowerStore?, defaults: UserDefaults = .standard, protected: @escaping () -> Bool,
         now: @escaping () -> Date = { .now }, reload: @escaping () -> Void) {
        (self.store, self.defaults, self.protected, self.now, self.reload) = (store, defaults, protected, now, reload)
    }

    /// `ask` tells the Mac whether to report.
    func connect(ask: @escaping (Bool) -> Void) {
        (self.ask, asking) = (ask, false)
    }

    func disconnect() {
        mac = nil
        ask = { _ in }
        asking = false
    }

    /// `offered` is false while the Mac is away and when it can't report.
    func update(_ mac: Source, offered: Bool, wanted: Bool) {
        self.mac = mac
        if protected() { clear() } else if !wanted { forget(address: mac.address, name: mac.name) }
        let next = offered && wanted && store != nil && !protected()
        guard next != asking else { return }
        asking = next
        // A Mac that went away has already stopped.
        if offered { ask(next) }
    }

    /// `payload` is nil when the link ends. The reading stays, with its time.
    func receive(_ payload: Data?) {
        guard let payload else { asking = false; return }
        guard asking, !protected(), let store, let mac, let power = try? JSONDecoder().decode(MacPower.self, from: payload),
              power.valid else { return }
        // A locked device refuses to write. The older reading is still true.
        guard (try? store.write(MacPowerReading(power: power, date: now()))) != nil else { return }
        source = mac
        changed = true
    }

    /// Forgetting a Mac by its address or name forgets its reading as well.
    func forget(address: String, name: String = "") {
        if source?.matches(address, name) == true { clear() }
    }

    func clear() {
        guard source != nil else { return }
        store?.clear()
        source = nil
        changed = true
    }

    /// iOS reloads a widget at most every 90 seconds and holds back the rest.
    /// So ask once, when the app goes and the widget can be seen.
    func left() {
        guard changed else { return }
        changed = false
        reload()
    }

    private var source: Source? {
        get { defaults.data(forKey: Self.sourceKey).flatMap { try? JSONDecoder().decode(Source.self, from: $0) } }
        set {
            if let newValue { defaults.set(try? JSONEncoder().encode(newValue), forKey: Self.sourceKey) }
            else { defaults.removeObject(forKey: Self.sourceKey) }
        }
    }
}

#if os(iOS)
import SwiftUI
import WidgetKit

extension MacBattery {
    static let shared = MacBattery(store: .shared, protected: { UserDefaults.standard.bool(forKey: ViewerPrivacy.key) }) {
        WidgetCenter.shared.reloadTimelines(ofKind: MacPowerStore.widget)
    }
}

extension ViewerCompanion {
    /// Unknown while the Mac is away, so only a clear no counts.
    var canReportPower: Bool { state != .unpaired && (!ready || supports(MacPower.feature)) }
}

/// Connects the open Mac with the setting that belongs to it.
struct MacBatteryLink: ViewModifier {
    @ObservedObject var companion: ViewerCompanion
    let mac: MacBattery.Source
    let wanted: Bool
    private let battery = MacBattery.shared

    private struct Input: Equatable {
        var mac: MacBattery.Source
        var offered, wanted: Bool
    }

    init(companion: ViewerCompanion, mac: MacBattery.Source, wanted: Bool) {
        (self.companion, self.mac, self.wanted) = (companion, mac, wanted)
    }

    func body(content: Content) -> some View {
        content
            .onAppear {
                battery.connect { [weak companion] in companion?.send(MacPowerRequest(report: $0), to: MacPower.feature) }
                companion.onFeature(MacPower.feature) { [weak battery] in battery?.receive($0) }
            }
            .onChange(of: Input(mac: mac, offered: companion.supports(MacPower.feature), wanted: wanted), initial: true) { _, input in
                battery.update(input.mac, offered: input.offered, wanted: input.wanted)
            }
            .onDisappear {
                companion.onFeature(MacPower.feature, nil)
                battery.disconnect()
            }
    }
}

struct MacBatterySection: View {
    /// The Mac is paired, and hasn't said that it can't report.
    let offered: Bool
    @Binding var on: Bool
    @AppStorage(ViewerPrivacy.key) private var protected = false

    private var usable: Bool { offered && !protected }

    var body: some View {
        Section {
            Toggle("Show Mac battery on Home Screen", isOn: Binding(get: { usable && on }, set: { on = $0 }))
                .disabled(!usable)
        } footer: {
            if protected {
                Text("Not available with Viewer protection.")
            } else if !offered {
                Text("Pair this Mac and update FastPort Host to use this.")
            } else {
                Text("The FastPort widget shows the last reading from this Mac while you were connected. Hidden while this device is locked.")
            }
        }
    }
}
#endif
