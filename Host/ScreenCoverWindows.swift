import AppKit
import ApplicationServices
import Carbon.HIToolbox
import os

/// Ends the process when the main thread stops responding while covers are up.
/// The covers belong to this process, so macOS removes them with it.
final class StallWatchdog: Sendable {
    static let limit: Duration = .seconds(5)
    // Stops during system sleep, so waking up is not a stall.
    private typealias Clock = SuspendingClock
    private struct State { var beat: Clock.Instant?; var engine: Int32? }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInteractive))

    init(stalled: @escaping @Sendable (_ engine: Int32?) -> Void) {
        timer.setEventHandler { [state] in
            let late = state.withLock { $0.beat.map { $0.duration(to: Clock.now) >= Self.limit } ?? false }
            if late { stalled(state.withLock { $0.engine }) }
        }
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.activate()
    }

    func start(engine: Int32?) { state.withLock { $0 = State(beat: Clock.now, engine: engine) } }
    func beat() { state.withLock { if $0.beat != nil { $0.beat = Clock.now } } }
    func stop() { state.withLock { $0.beat = nil } }
    deinit { timer.cancel() }
}

final class CoverWindow: NSPanel {
    let message = NSTextField(wrappingLabelWithString: "")

    init(frame: CGRect) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        backgroundColor = .black
        isOpaque = true
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        message.textColor = NSColor(white: 0.45, alpha: 1)
        message.font = .systemFont(ofSize: 17)
        message.alignment = .center
        message.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(message)
        contentView = content
        NSLayoutConstraint.activate([
            message.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            message.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            message.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor, multiplier: 0.7),
        ])
        setFrame(frame, display: false)
    }

    // The app the viewer is using keeps the keyboard.
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    static func text(keys: Bool) -> String {
        keys ? String(localized: "FastPort is in use. Click or press any key to restore this screen.")
            : String(localized: "FastPort is in use. Click to restore this screen.")
    }
}

@MainActor
final class MacScreenCovers: ScreenCoverSystem {
    static let input: NSEvent.EventTypeMask = [
        .keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .systemDefined,
    ]
    private var windows: [CoverWindow] = []
    private var monitors: [Any] = []
    private var observers: [(NotificationCenter, any NSObjectProtocol)] = []
    private var timer: Timer?
    private var activity: (any NSObjectProtocol)?
    private lazy var watchdog = StallWatchdog { engine in
        if let engine { kill(engine, SIGTERM) }
        _exit(70)
    }

    var screens: [CoverScreen] {
        NSScreen.screens.compactMap { screen in
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
                .map { CoverScreen(id: $0.uint32Value, frame: screen.frame) }
        }
    }

    func isMirrored(_ display: UInt32) -> Bool { CGDisplayIsInMirrorSet(display) != 0 }
    var canWatchKeys: Bool { AXIsProcessTrusted() }
    var keysArrive: Bool { !IsSecureEventInputEnabled() }

    /// Media keys arrive as a system event. Other system events are not input.
    static func isPress(_ event: NSEvent) -> Bool {
        event.type != .systemDefined || event.subtype.rawValue == 8
    }

    /// 0 for hardware, otherwise the process that posted the event.
    static func source(of event: NSEvent) -> Int64? {
        event.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID)
    }

    func watch(engine: Int32?, input: @escaping (Int64?) -> Void,
               interrupted: @escaping (ScreenCoverReason) -> Void, tick: @escaping @MainActor () -> Void) -> Bool {
        stopWatching()
        let press = { (event: NSEvent) in
            if Self.isPress(event) { input(Self.source(of: event)) }
        }
        // Global covers other apps, local covers clicks on the covers themselves.
        guard let global = NSEvent.addGlobalMonitorForEvents(matching: Self.input, handler: press) else { return false }
        monitors.append(global)
        guard let local = NSEvent.addLocalMonitorForEvents(matching: Self.input, handler: { press($0); return $0 }) else {
            stopWatching()
            return false
        }
        monitors.append(local)

        let workspace = NSWorkspace.shared.notificationCenter
        observe(.default, NSApplication.didChangeScreenParametersNotification) { interrupted(.displaysChanged) }
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
                     NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification] {
            observe(workspace, name) { interrupted(.sleep) }
        }
        observe(workspace, NSWorkspace.sessionDidResignActiveNotification) { interrupted(.session) }
        observe(DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsLocked")) {
            interrupted(.session)
        }

        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                         reason: "Screen covers")
        watchdog.start(engine: engine)
        let timer = Timer(timeInterval: 1, repeats: true) { [watchdog] _ in
            watchdog.beat()
            MainActor.assumeIsolated { tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        return true
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, _ action: @escaping @MainActor () -> Void) {
        observers.append((center, center.addObserver(forName: name, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { action() }
        }))
    }

    func stopWatching() {
        watchdog.stop()
        timer?.invalidate()
        timer = nil
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors = []
        for (center, observer) in observers { center.removeObserver(observer) }
        observers = []
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    func cover(_ screen: CoverScreen) -> Bool {
        let window = CoverWindow(frame: screen.frame)
        windows.append(window)
        window.orderFrontRegardless()
        return window.isVisible && window.frame == screen.frame
    }

    func explain(keys: Bool) {
        for window in windows { window.message.stringValue = CoverWindow.text(keys: keys) }
    }

    func removeCovers() {
        for window in windows {
            window.orderOut(nil)
            window.close()
        }
        windows = []
    }
}
