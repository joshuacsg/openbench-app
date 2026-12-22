import Combine
import Foundation

/// A visual cover for the Mac's own screens while a viewer uses the temporary
/// display. It is a convenience. It does not lock the Mac or protect anything.

struct CoverScreen: Equatable {
    var id: UInt32
    var frame: CGRect
}

/// Everything that touches real screens, events and timers. Tests use a fake.
@MainActor
protocol ScreenCoverSystem: AnyObject {
    var screens: [CoverScreen] { get }
    func isMirrored(_ display: UInt32) -> Bool
    /// Without Accessibility access a key press at the Mac would go unnoticed.
    var canWatchKeys: Bool { get }
    /// False while macOS hides key presses, such as in a password field.
    var keysArrive: Bool { get }
    /// Starts watching for a way out. False leaves nothing running.
    func watch(engine: Int32?, input: @escaping (_ sourceProcess: Int64?) -> Void,
               interrupted: @escaping (ScreenCoverReason) -> Void, tick: @escaping @MainActor () -> Void) -> Bool
    func stopWatching()
    func cover(_ screen: CoverScreen) -> Bool
    func explain(keys: Bool)
    func removeCovers()
}

@MainActor
final class ScreenCoverController: ObservableObject {
    static let limit: Duration = .seconds(60 * 60)
    static let pause: Duration = .seconds(30)
    private static let allowedKey = "host.screenCover.allowed.v1"

    @Published private(set) var covered = 0
    /// The Mac's owner opts in here. A viewer cannot change it.
    @Published var allowed: Bool {
        didSet {
            guard allowed != oldValue else { return }
            save(allowed)
            if !allowed, covered > 0 { restore(.turnedOff) } else { onChange?(nil) }
        }
    }
    var onChange: ((ScreenCoverReason?) -> Void)?

    private let system: any ScreenCoverSystem
    private let now: () -> ContinuousClock.Instant
    private let save: (Bool) -> Void
    private var layout: [CoverScreen] = []
    private var endsAt: ContinuousClock.Instant?
    private var blockedUntil: ContinuousClock.Instant?
    private var keysArrive = true

    init(system: any ScreenCoverSystem, allowed: Bool, now: @escaping () -> ContinuousClock.Instant = { .now },
         save: @escaping (Bool) -> Void) {
        (self.system, self.allowed, self.now, self.save) = (system, allowed, now, save)
    }

    convenience init(system: any ScreenCoverSystem) {
        self.init(system: system, allowed: UserDefaults.standard.bool(forKey: Self.allowedKey),
                  save: { UserDefaults.standard.set($0, forKey: Self.allowedKey) })
    }

    /// Covers every screen except the ones in `virtual`. Returns why not.
    /// `remote` lists the processes whose input belongs to the viewer.
    func darken(display: UInt32?, virtual: Set<UInt32>, engine: Int32?) -> ScreenCoverReason? {
        guard allowed else { return .notAllowed }
        guard covered == 0 else { return nil }
        if let blockedUntil, now() < blockedUntil { return .wait }
        guard system.canWatchKeys else { return .accessibility }
        let screens = system.screens
        guard let display, screens.contains(where: { $0.id == display }), !system.isMirrored(display) else {
            return .notShowing
        }
        let physical = screens.filter { $0.id != display && !virtual.contains($0.id) }
        guard !physical.isEmpty else { return .noScreens }

        // The way out has to work before the first cover appears.
        let remote = Set([engine, ProcessInfo.processInfo.processIdentifier].compactMap { $0 }.map(Int64.init))
        layout = screens
        guard system.watch(engine: engine, input: { [weak self] source in
            // Unknown and hardware sources both count as someone at the Mac.
            if let source, remote.contains(source) { return }
            self?.restore(.local)
        }, interrupted: { [weak self] in self?.interrupted($0) }, tick: { [weak self] in self?.tick() }) else {
            return .failed
        }
        for screen in physical where !system.cover(screen) {
            system.removeCovers()
            system.stopWatching()
            return .failed
        }
        keysArrive = system.keysArrive
        system.explain(keys: keysArrive)
        endsAt = now().advanced(by: Self.limit)
        covered = physical.count
        return nil
    }

    /// Safe to call at any time and any number of times.
    func restore(_ reason: ScreenCoverReason?) {
        guard covered > 0 else { return }
        system.removeCovers()
        system.stopWatching()
        covered = 0
        endsAt = nil
        // Someone at the Mac wants the screen. Don't let the viewer take it straight back.
        if reason == .local { blockedUntil = now().advanced(by: Self.pause) }
        onChange?(reason)
    }

    private func interrupted(_ reason: ScreenCoverReason) {
        // macOS repeats this notification when nothing moved.
        if reason == .displaysChanged, system.screens == layout { return }
        restore(reason)
    }

    private func tick() {
        guard covered > 0 else { return }
        if system.screens != layout { return restore(.displaysChanged) }
        if !system.canWatchKeys { return restore(.accessibility) }
        if let endsAt, now() >= endsAt { return restore(.timeLimit) }
        if system.keysArrive != keysArrive {
            keysArrive.toggle()
            system.explain(keys: keysArrive)
        }
    }
}
