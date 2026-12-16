// Offline only. Run from the project root on macOS:
// d=$(mktemp -d) && TMPDIR="$d" swiftc -module-cache-path "$d/modules" -parse-as-library -import-objc-header Host/CGVirtualDisplayPrivate.h Host/VirtualDisplay.swift Host/VirtualDisplayManager.swift Tests/AdaptiveDisplayTests.swift -o "$d/check" && "$d/check"

import Foundation
import CoreGraphics

@MainActor
private final class FakeDisplay: ManagedVirtualDisplay {
    let config: VirtualDisplayConfig
    let displayID: CGDirectDisplayID
    let currentMode: (points: CGSize, pixels: CGSize, refreshRate: Double)? = nil
    let terminate: @MainActor (any ManagedVirtualDisplay) -> Void

    init(_ config: VirtualDisplayConfig, terminate: @escaping @MainActor (any ManagedVirtualDisplay) -> Void) {
        self.config = config
        // Intentionally reuse IDs, including after a resize.
        displayID = config.isAdaptive ? 42 : 41
        self.terminate = terminate
    }
}

@MainActor
private final class FakeFactory {
    weak var adaptive: FakeDisplay?
    weak var persistent: FakeDisplay?
    var attempts = 0
    var fail = false

    func create(_ config: VirtualDisplayConfig,
                terminate: @escaping @MainActor (any ManagedVirtualDisplay) -> Void) throws -> any ManagedVirtualDisplay {
        attempts += 1
        if fail { throw VirtualDisplayError.createFailed }
        let display = FakeDisplay(config, terminate: terminate)
        if config.isAdaptive { adaptive = display } else { persistent = display }
        return display
    }

    func manager(enabled: Bool = false, supported: Bool = true) -> VirtualDisplayManager {
        VirtualDisplayManager(isEnabled: enabled, preset: .p1200, hiDPI: false,
                              isSupported: supported, makeDisplay: create)
    }
}

@main
@MainActor
struct AdaptiveDisplayTests {
    static func main() throws {
        try geometry()
        try lifecycle()
        try failures()
        try releaseManager()
        print("Adaptive display offline tests passed")
    }

    private static func geometry() throws {
        let persistent = VirtualDisplayConfig(preset: .p1080, hiDPI: false)
        precondition(persistent.width == 1920 && persistent.height == 1080 && persistent.scale == 1)
        precondition(persistent.name == "FastPort Display" && persistent.serial == 1)
        for (edge, short) in [(960, 600), (1120, 700), (1280, 800), (1440, 900)] {
            let fixed = try VirtualDisplayConfig(longEdge: edge, aspect: 1.6)
            let portrait = try VirtualDisplayConfig(longEdge: edge, aspect: 1 / 1.6)
            let square = try VirtualDisplayConfig(longEdge: edge, aspect: 1)
            precondition(fixed.width == edge && fixed.height == short)
            precondition(portrait.width == short && portrait.height == edge)
            precondition(square.width == edge && square.height == edge)
            for config in [fixed, portrait, square] {
                precondition(config.scale == 2 && config.refreshRate == 60)
                precondition(config.serial != persistent.serial && config.name != persistent.name)
            }
        }
        let phone = try VirtualDisplayConfig(longEdge: 1280, aspect: 393 / 852)
        let rotated = try VirtualDisplayConfig(longEdge: 1280, aspect: 852 / 393)
        precondition(phone.width == 590 && phone.height == 1280)
        precondition(rotated.width == 1280 && rotated.height == 590)
        let narrow = try VirtualDisplayConfig(longEdge: 960, aspect: .leastNonzeroMagnitude)
        let wide = try VirtualDisplayConfig(longEdge: 960, aspect: .greatestFiniteMagnitude)
        precondition(narrow.width == 480 && wide.height == 480)
        for edge in [Int.min, 0, 959, 1000, 1441, Int.max] {
            do {
                _ = try VirtualDisplayConfig(longEdge: edge, aspect: 1.6)
                preconditionFailure("Accepted invalid edge")
            } catch VirtualDisplayError.invalidGeometry {}
        }
    }

    private static func lifecycle() throws {
        let factory = FakeFactory()
        let manager = factory.manager(enabled: true)
        let original = ObjectIdentifier(factory.persistent!)
        precondition(!manager.isAdaptive)
        var changes = 0
        manager.onDisplayChanged = { changes += 1 }
        manager.endAdaptiveDisplay()
        let id = try manager.beginAdaptiveDisplay(longEdge: 1280, aspect: 1.6)
        precondition(id == 42 && manager.isAdaptive && changes == 1)
        let same = try manager.beginAdaptiveDisplay(longEdge: 1280, aspect: 1.60001)
        precondition(same == id && changes == 1 && factory.attempts == 2)
        for ratio: Double in [0, -1, .nan, .infinity, -.infinity] {
            do {
                _ = try manager.beginAdaptiveDisplay(longEdge: 1280, aspect: ratio)
                preconditionFailure("Accepted invalid ratio")
            } catch VirtualDisplayError.invalidGeometry {}
        }
        precondition(changes == 1 && factory.attempts == 2 && manager.isAdaptive)
        var stale = factory.adaptive!
        _ = try manager.beginAdaptiveDisplay(longEdge: 1280, aspect: 0.625)
        stale.terminate(stale)
        precondition(manager.isAdaptive && changes == 2 && factory.adaptive !== stale)
        precondition(manager.display.map(ObjectIdentifier.init) == original)
        stale = factory.adaptive!
        stale.terminate(stale)
        stale.terminate(stale)
        precondition(!manager.isAdaptive && changes == 3 && manager.statusMessage == nil)
        _ = try manager.beginAdaptiveDisplay(longEdge: 960, aspect: 1)
        manager.endAdaptiveDisplay()
        manager.endAdaptiveDisplay()
        precondition(factory.adaptive == nil && changes == 5)
        precondition(manager.isEnabled && manager.preset == .p1200 && !manager.hiDPI)
        precondition(manager.display.map(ObjectIdentifier.init) == original)
        _ = try manager.beginAdaptiveDisplay(longEdge: 1440, aspect: 1.6)
        manager.destroy()
        manager.destroy()
        precondition(factory.persistent == nil && factory.adaptive == nil && !manager.isAdaptive && changes == 7)
    }

    private static func releaseManager() throws {
        let factory = FakeFactory()
        var manager: VirtualDisplayManager? = factory.manager(enabled: true)
        _ = try manager!.beginAdaptiveDisplay(longEdge: 960, aspect: 1.6)
        factory.fail = true
        do {
            _ = try manager!.beginAdaptiveDisplay(longEdge: 1440, aspect: 1.6)
            preconditionFailure("Expected failed replacement")
        } catch VirtualDisplayError.createFailed {}
        precondition(factory.persistent != nil && factory.adaptive == nil)
        factory.fail = false
        _ = try manager!.beginAdaptiveDisplay(longEdge: 1120, aspect: 1.6)
        manager = nil
        precondition(factory.persistent == nil && factory.adaptive == nil)
    }

    private static func failures() throws {
        let factory = FakeFactory()
        let unsupported = factory.manager(supported: false)
        do {
            _ = try unsupported.beginAdaptiveDisplay(longEdge: 960, aspect: 1)
            preconditionFailure("Created unsupported display")
        } catch VirtualDisplayError.unsupported {}
        precondition(factory.attempts == 0)

        let manager = factory.manager()
        var changes = 0
        manager.onDisplayChanged = { changes += 1 }
        for replacing in [false, true] {
            if replacing {
                factory.fail = false
                _ = try manager.beginAdaptiveDisplay(longEdge: 960, aspect: 1)
            }
            factory.fail = true
            do {
                _ = try manager.beginAdaptiveDisplay(longEdge: 1120, aspect: 1)
                preconditionFailure("Ignored creation failure")
            } catch VirtualDisplayError.createFailed {}
            precondition(!manager.isAdaptive && factory.adaptive == nil)
            precondition(changes == (replacing ? 2 : 0))
            precondition(!manager.isEnabled && manager.display == nil)
        }
    }
}
