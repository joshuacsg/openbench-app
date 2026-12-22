import Foundation
import IOKit.ps

/// Reports the Mac's battery to a paired viewer that asked for it, on change
/// and at most once a minute.
@MainActor
final class HostPower: HostFeature {
    static let name = MacPower.feature
    static let worksInViewOnly = true

    typealias Read = @MainActor () -> [[String: Any]]
    /// Starts watching for changes and returns how to stop.
    typealias Observe = @MainActor (@escaping @MainActor () -> Void) -> (() -> Void)?

    private let read: Read
    private let observe: Observe
    private let interval: Duration
    private var send: ((MacPower) -> Void)?
    private var stopObserving: (() -> Void)?
    private var last: (power: MacPower, time: ContinuousClock.Instant)?
    private var waiting: Task<Void, Never>?

    init(read: @escaping Read = HostPower.sources, observe: @escaping Observe = HostPower.changes,
         interval: Duration = .seconds(60)) {
        (self.read, self.observe, self.interval) = (read, observe, interval)
    }

    func attached(_ reply: HostFeatureReply) { attach { reply.send($0) } }

    func attach(_ send: @escaping (MacPower) -> Void) {
        detached()
        self.send = send
    }

    func receive(_ payload: Data) {
        guard send != nil, let request = try? JSONDecoder().decode(MacPowerRequest.self, from: payload) else { return }
        guard request.report else { stop(); return }
        guard stopObserving == nil else { return }
        stopObserving = observe { [weak self] in self?.update() } ?? {}
        update()
    }

    func detached() {
        stop()
        send = nil
    }

    private func stop() {
        waiting?.cancel()
        waiting = nil
        stopObserving?()
        stopObserving = nil
        last = nil
    }

    private func update() {
        guard waiting == nil, let send else { return }
        let power = Self.power(from: read())
        guard power != last?.power else { return }
        if let last, last.time.duration(to: .now) < interval {
            // Report what is true when the minute ends, not every step before it.
            waiting = Task { [weak self] in
                try? await Task.sleep(until: last.time.advanced(by: self?.interval ?? .zero), clock: .continuous)
                guard !Task.isCancelled, let self else { return }
                self.waiting = nil
                self.update()
            }
            return
        }
        last = (power, .now)
        send(power)
    }

    static func power(from sources: [[String: Any]]) -> MacPower {
        guard let battery = sources.first(where: { $0[kIOPSTypeKey] as? String == kIOPSInternalBatteryType }) else {
            return MacPower(battery: nil, charging: false, adapter: true)
        }
        // Capacity is a share of the maximum, which macOS normally reports as 100.
        var percent: Int?
        if let now = battery[kIOPSCurrentCapacityKey] as? Int, let full = battery[kIOPSMaxCapacityKey] as? Int, full > 0 {
            percent = min(100, max(0, Int((Double(now) / Double(full) * 100).rounded())))
        }
        return MacPower(battery: percent, charging: battery[kIOPSIsChargingKey] as? Bool ?? false,
                        adapter: battery[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue)
    }

    static func sources() -> [[String: Any]] {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return [] }
        return list.compactMap { IOPSGetPowerSourceDescription(info, $0)?.takeUnretainedValue() as? [String: Any] }
    }

    private final class Observer {
        let changed: @MainActor () -> Void
        init(_ changed: @escaping @MainActor () -> Void) { self.changed = changed }
    }

    static func changes(_ changed: @escaping @MainActor () -> Void) -> (() -> Void)? {
        let observer = Observer(changed)
        guard let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let observer = Unmanaged<Observer>.fromOpaque(context).takeUnretainedValue()
            // The source is attached to the main run loop below.
            MainActor.assumeIsolated { observer.changed() }
        }, Unmanaged.passUnretained(observer).toOpaque())?.takeRetainedValue() else { return nil }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        return {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode)
            withExtendedLifetime(observer) {}
        }
    }
}
