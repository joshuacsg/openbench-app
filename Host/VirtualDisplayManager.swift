// VirtualDisplayManager.swift — persisted settings + lifecycle for the
// FastPort virtual display.
//
// Independent of streaming: the display exists whenever it is enabled.
// Any create / destroy / resize fires `onDisplayChanged` so HostManager
// can restart flux-host, whose display list is fixed at launch.

import Foundation
import CoreGraphics
import AppKit

@MainActor
final class VirtualDisplayManager: ObservableObject {
    @Published var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey)
            reconcile()
        }
    }
    @Published var preset: VirtualDisplayPreset {
        didSet {
            guard preset != oldValue else { return }
            UserDefaults.standard.set(preset.rawValue, forKey: Self.presetKey)
            reconcile()
        }
    }
    @Published var hiDPI: Bool {
        didSet {
            guard hiDPI != oldValue else { return }
            UserDefaults.standard.set(hiDPI, forKey: Self.hiDPIKey)
            reconcile()
        }
    }

    /// The settings and summary always refer to the persistent display.
    @Published private(set) var display: (any ManagedVirtualDisplay)?
    @Published private var adaptiveDisplay: (any ManagedVirtualDisplay)?
    var isAdaptive: Bool { adaptiveDisplay != nil }

    /// Last error / notice (unsupported, creation failed, terminated).
    @Published private(set) var statusMessage: String?

    typealias Factory = @MainActor (
        VirtualDisplayConfig, @escaping @MainActor (any ManagedVirtualDisplay) -> Void
    ) throws -> any ManagedVirtualDisplay
    private let makeDisplay: Factory
    let isSupported: Bool

    /// Called after the display was created, destroyed or recreated.
    var onDisplayChanged: (() -> Void)?

    private static let enabledKey = "host.virtualDisplay.enabled"
    private static let presetKey = "host.virtualDisplay.preset"
    private static let hiDPIKey = "host.virtualDisplay.hiDPI"

    convenience init() {
        let defaults = UserDefaults.standard
        let preset = defaults.string(forKey: Self.presetKey)
            .flatMap(VirtualDisplayPreset.init(rawValue:)) ?? .p1080
        let hiDPI = defaults.bool(forKey: Self.hiDPIKey)
        // `--virtual-display` enables it for this launch only (not
        // persisted) — for scripted testing, like `--autostart`.
        let isEnabled = defaults.bool(forKey: Self.enabledKey)
            || ProcessInfo.processInfo.arguments.contains("--virtual-display")

        self.init(isEnabled: isEnabled, preset: preset, hiDPI: hiDPI,
                  isSupported: VirtualDisplay.isSupported, makeDisplay: VirtualDisplay.init)

        // Remove the display on quit, whatever path the quit takes.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.destroy() }
        }
    }

    /// Allows offline lifecycle tests without reading defaults or creating screens.
    init(isEnabled: Bool, preset: VirtualDisplayPreset, hiDPI: Bool,
         isSupported: Bool, makeDisplay: @escaping Factory) {
        self.isEnabled = isEnabled
        self.preset = preset
        self.hiDPI = hiDPI
        self.isSupported = isSupported
        self.makeDisplay = makeDisplay
        if !isSupported {
            statusMessage = VirtualDisplayError.unsupported.errorDescription
        }
        reconcile()
    }

    var config: VirtualDisplayConfig {
        VirtualDisplayConfig(preset: preset, hiDPI: hiDPI)
    }

    /// Human-readable summary of the live display, e.g.
    /// "ID 5 · 1920×1080 pt · 3840×2160 px · 60 Hz".
    var summary: String? {
        guard let display else { return nil }
        guard let mode = display.currentMode else { return "ID \(display.displayID)" }
        var text = "ID \(display.displayID) · \(Int(mode.points.width))×\(Int(mode.points.height)) pt"
        if mode.pixels != mode.points {
            text += " · \(Int(mode.pixels.width))×\(Int(mode.pixels.height)) px"
        }
        return text + " · \(Int(mode.refreshRate.rounded())) Hz"
    }

    /// Bring the live display in line with the settings.
    private func reconcile() {
        guard isEnabled else {
            if display != nil {
                display = nil
                onDisplayChanged?()
            }
            return
        }
        guard isSupported else {
            statusMessage = VirtualDisplayError.unsupported.errorDescription
            return
        }
        if let display, display.config == config { return }

        // Resolution / HiDPI changes need a fresh descriptor (maxPixels
        // is fixed at creation), so recreate rather than re-apply.
        let hadDisplay = display != nil
        display = nil
        do {
            let created = try create(config)
            display = created
            statusMessage = nil
            print("[VirtualDisplay] created id=\(created.displayID) \(preset.rawValue) hiDPI=\(config.hiDPI)")
            // Mode selection may settle a moment later; refresh the
            // published summary once it has.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.objectWillChange.send()
            }
            onDisplayChanged?()
        } catch {
            print("[VirtualDisplay] create failed: \(error)")
            statusMessage = error.localizedDescription
            if hadDisplay { onDisplayChanged?() }
        }
    }

    private func create(_ config: VirtualDisplayConfig) throws -> any ManagedVirtualDisplay {
        try makeDisplay(config) { [weak self] terminated in
            self?.handleTermination(of: terminated)
        }
    }

    /// The caller owns debounce and stream routing. Invalid requests leave
    /// any current lease intact. A failed replacement ends the old lease.
    func beginAdaptiveDisplay(longEdge: Int, aspect: Double) throws -> UInt32 {
        let requested = try VirtualDisplayConfig(longEdge: longEdge, aspect: aspect)
        guard isSupported else { throw VirtualDisplayError.unsupported }
        if let adaptiveDisplay, adaptiveDisplay.config == requested {
            return adaptiveDisplay.displayID
        }

        // Release the old descriptor before reusing its serial. Notify once
        // for the whole transition, including removal on replacement failure.
        let replacing = isAdaptive
        if replacing { adaptiveDisplay = nil }
        do {
            let created = try create(requested)
            adaptiveDisplay = created
            onDisplayChanged?()
            return created.displayID
        } catch {
            if replacing { onDisplayChanged?() }
            throw error
        }
    }

    func endAdaptiveDisplay() {
        guard isAdaptive else { return }
        adaptiveDisplay = nil
        onDisplayChanged?()
    }

    /// Quit paths release both displays in one topology change.
    func destroy() {
        guard display != nil || isAdaptive else { return }
        adaptiveDisplay = nil
        display = nil
        onDisplayChanged?()
    }

    private func handleTermination(of terminated: any ManagedVirtualDisplay) {
        if adaptiveDisplay === terminated {
            endAdaptiveDisplay()
        } else if display === terminated {
            display = nil
            statusMessage = "Virtual display was removed by the system"
            onDisplayChanged?()
        }
    }
}
