// VirtualDisplay.swift — a virtual monitor via the private CGVirtualDisplay API.
//
// Same approach as DeskPad / BetterDisplay: WindowServer treats the
// display as a real extended desktop, so a viewer can stream it to an
// external monitor. The display lives exactly as long as the
// `VirtualDisplay` object; releasing it removes the display.
//
// The private classes are declared in CGVirtualDisplayPrivate.h
// (weak-imported). Always check `VirtualDisplay.isSupported` first.

import Foundation
import CoreGraphics

/// A resolution the virtual display can be created at, in points.
enum VirtualDisplayPreset: String, CaseIterable, Identifiable {
    case p1080 = "1920x1080"
    case p1200 = "1920x1200"
    case p1440 = "2560x1440"
    case p2160 = "3840x2160"

    var id: String { rawValue }

    var width: Int {
        switch self {
        case .p1080, .p1200: return 1920
        case .p1440: return 2560
        case .p2160: return 3840
        }
    }

    var height: Int {
        switch self {
        case .p1080: return 1080
        case .p1200: return 1200
        case .p1440: return 1440
        case .p2160: return 2160
        }
    }

    var label: String { "\(width) × \(height)" }
}

struct VirtualDisplayConfig: Equatable {
    let width: Int
    let height: Int
    let hiDPI: Bool
    let refreshRate: Double
    let isAdaptive: Bool

    init(preset: VirtualDisplayPreset, hiDPI: Bool, refreshRate: Double = 60) {
        width = preset.width
        height = preset.height
        self.hiDPI = hiDPI
        self.refreshRate = refreshRate
        isAdaptive = false
    }

    /// Aspect is width / height. Pass 1.6 for the fixed 16:10 shape.
    /// Compare resolved point sizes so small ratio changes can reuse a lease.
    init(longEdge: Int, aspect: Double) throws {
        guard [960, 1120, 1280, 1440].contains(longEdge),
              aspect.isFinite, aspect > 0 else {
            throw VirtualDisplayError.invalidGeometry
        }
        // Keep the short edge usable (at least 960 backing pixels). Both
        // branches are bounded by longEdge even for extreme finite ratios.
        let edge = Double(longEdge)
        let short = max(480, Int((aspect >= 1 ? edge / aspect : edge * aspect).rounded()))
        width = aspect >= 1 ? longEdge : short
        height = aspect >= 1 ? short : longEdge
        hiDPI = true
        refreshRate = 60
        isAdaptive = true
    }

    var name: String { isAdaptive ? "FastPort Adaptive Display" : "FastPort Display" }
    var serial: UInt32 { isAdaptive ? 2 : 1 }

    /// Backing-store scale: HiDPI renders 2 pixels per point.
    var scale: Int { hiDPI ? 2 : 1 }
}

enum VirtualDisplayError: LocalizedError {
    case invalidGeometry
    case unsupported
    case createFailed
    case applyFailed

    var errorDescription: String? {
        switch self {
        case .invalidGeometry:
            return "Expected a long edge of 960, 1120, 1280 or 1440 points and a finite positive aspect ratio"
        case .unsupported:
            return "Virtual display unavailable: this macOS lacks the private CGVirtualDisplay API"
        case .createFailed:
            return "Virtual display could not be created"
        case .applyFailed:
            return "Virtual display rejected the requested mode"
        }
    }
}

@MainActor
protocol ManagedVirtualDisplay: AnyObject {
    var config: VirtualDisplayConfig { get }
    var displayID: CGDirectDisplayID { get }
    var currentMode: (points: CGSize, pixels: CGSize, refreshRate: Double)? { get }
}

@MainActor
final class VirtualDisplay: ManagedVirtualDisplay {
    private let lifetime: DisplayLifetime

    /// True when all four private classes exist at runtime.
    static var isSupported: Bool {
        ["CGVirtualDisplay", "CGVirtualDisplayDescriptor",
         "CGVirtualDisplaySettings", "CGVirtualDisplayMode"]
            .allSatisfy { NSClassFromString($0) != nil }
    }

    let config: VirtualDisplayConfig
    let displayID: CGDirectDisplayID
    private let display: CGVirtualDisplay

    /// Only report termination while the owner still holds this display.
    /// WindowServer may reuse the numeric ID after a resize.
    init(
        config: VirtualDisplayConfig,
        onTerminate: @escaping @MainActor (any ManagedVirtualDisplay) -> Void
    ) throws {
        guard Self.isSupported else { throw VirtualDisplayError.unsupported }

        let descriptor = CGVirtualDisplayDescriptor()
        descriptor.queue = DispatchQueue.main
        descriptor.name = config.name
        descriptor.maxPixelsWide = UInt32(config.width * config.scale)
        descriptor.maxPixelsHigh = UInt32(config.height * config.scale)
        // Physical size at ~110 points per inch (a typical desktop
        // monitor) so macOS picks sensible UI scaling defaults.
        descriptor.sizeInMillimeters = CGSize(
            width: Double(config.width) / 110 * 25.4,
            height: Double(config.height) / 110 * 25.4
        )
        // Stable identity so macOS remembers the display arrangement
        // across launches.
        descriptor.vendorID = 0x4650  // "FP"
        descriptor.productID = 0x0001
        descriptor.serialNum = config.serial
        let lifetime = DisplayLifetime(onTerminate: onTerminate)
        descriptor.terminationHandler = { _, _ in
            MainActor.assumeIsolated { lifetime.terminate() }
        }

        guard let display = CGVirtualDisplay(descriptor: descriptor),
              display.displayID != kCGNullDirectDisplay else {
            throw VirtualDisplayError.createFailed
        }

        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = config.hiDPI ? 1 : 0
        // Modes are given in points; with hiDPI set, WindowServer also
        // offers each at 2× backing pixels (bounded by maxPixels).
        settings.modes = [
            CGVirtualDisplayMode(
                width: UInt(config.width),
                height: UInt(config.height),
                refreshRate: config.refreshRate
            ),
        ]
        guard display.apply(settings) else { throw VirtualDisplayError.applyFailed }

        guard !lifetime.ended else { throw VirtualDisplayError.createFailed }
        self.display = display
        self.displayID = display.displayID
        self.lifetime = lifetime
        self.config = config
        selectMode()
        guard !lifetime.ended else { throw VirtualDisplayError.createFailed }
        lifetime.owner = self
    }

    /// Whether a display is the temporary one, even if an earlier run made it.
    static func isTemporary(_ id: CGDirectDisplayID) -> Bool {
        CGDisplayVendorNumber(id) == 0x4650 && CGDisplaySerialNumber(id) == 2
    }

    /// Current size in points and backing pixels, read back from
    /// CoreGraphics (nil if the display is gone).
    var currentMode: (points: CGSize, pixels: CGSize, refreshRate: Double)? {
        guard let mode = CGDisplayCopyDisplayMode(displayID) else { return nil }
        return (
            CGSize(width: mode.width, height: mode.height),
            CGSize(width: mode.pixelWidth, height: mode.pixelHeight),
            mode.refreshRate
        )
    }

    /// WindowServer activates the 1× variant by default; switch to the
    /// mode matching the config (the 2× one for HiDPI). The mode list
    /// can lag creation slightly, so retry briefly.
    private func selectMode(attempt: Int = 0) {
        guard !lifetime.ended else { return }
        func matches(_ mode: CGDisplayMode) -> Bool {
            mode.width == config.width && mode.height == config.height &&
            mode.pixelWidth == config.width * config.scale &&
            mode.pixelHeight == config.height * config.scale
        }
        if let current = CGDisplayCopyDisplayMode(displayID), matches(current) { return }
        guard attempt < 10 else {
            print("[VirtualDisplay] requested mode did not settle for id=\(displayID)")
            // A lease must never silently fall back to 1×.
            if config.isAdaptive { lifetime.terminate() }
            return
        }
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        let modes = (CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode]) ?? []
        if let mode = modes.first(where: matches), applyMode(mode), !config.isAdaptive {
            return
        }
        // Recheck adaptive modes even after a successful configuration.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.selectMode(attempt: attempt + 1)
        }
    }

    private func applyMode(_ mode: CGDisplayMode) -> Bool {
        var configRef: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configRef) == .success else { return false }
        guard CGConfigureDisplayWithDisplayMode(configRef, displayID, mode, nil) == .success else {
            CGCancelDisplayConfiguration(configRef)
            return false
        }
        return CGCompleteDisplayConfiguration(configRef, .forSession) == .success
    }
}

/// The descriptor retains its handler. A weak owner prevents a retain cycle
/// and makes callbacks for released displays harmless.
@MainActor
private final class DisplayLifetime {
    weak var owner: VirtualDisplay?
    private(set) var ended = false
    private let onTerminate: @MainActor (any ManagedVirtualDisplay) -> Void

    init(onTerminate: @escaping @MainActor (any ManagedVirtualDisplay) -> Void) {
        self.onTerminate = onTerminate
    }

    func terminate() {
        guard !ended else { return }
        ended = true
        if let owner { onTerminate(owner) }
    }
}
