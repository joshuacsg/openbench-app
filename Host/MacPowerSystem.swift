import ApplicationServices
import Carbon.HIToolbox
import IOKit.pwr_mgt

/// The real Mac. Nothing here runs in a test, apart from the key lookup and
/// building the events.
@MainActor
final class MacPowerSystem: PowerSystem {
    /// Posting keys to other apps needs Accessibility.
    var canLock: Bool { AXIsProcessTrusted() }

    /// The function is public, the key is not documented. macOS leaves it out
    /// while the screen is unlocked, so its absence never confirms anything.
    var isLocked: Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return (session?["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue ?? false
    }

    /// There is no public call that locks the screen. This presses the Lock
    /// Screen shortcut from the Apple menu.
    func lock() -> Bool {
        guard let events = Self.lockShortcut(key: Self.currentLayout.flatMap { Self.keyCode(typing: "q", in: $0) })
        else { return false }
        for event in events { event.post(tap: .cghidEventTap) }
        return true
    }

    func sleep() -> Bool {
        let power = IOPMFindPowerManagement(mach_port_t(MACH_PORT_NULL))
        guard power != 0 else { return false }
        defer { IOServiceClose(power) }
        return IOPMSleepSystem(power) == kIOReturnSuccess
    }

    var timeAsleep: Duration {
        var scale = mach_timebase_info_data_t()
        mach_timebase_info(&scale)
        let running = mach_absolute_time(), all = mach_continuous_time()
        return .nanoseconds(Int64(all > running ? all - running : 0) * Int64(scale.numer) / Int64(scale.denom))
    }

    // MARK: Shortcut

    static func lockShortcut(key: CGKeyCode?) -> [CGEvent]? {
        guard let key else { return nil }
        let events = [true, false].compactMap { down in
            let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)
            event?.flags = [.maskCommand, .maskControl]
            return event
        }
        return events.count == 2 ? events : nil
    }

    static var currentLayout: Data? {
        TISCopyCurrentASCIICapableKeyboardLayoutInputSource().flatMap { layout(of: $0.takeRetainedValue()) }
    }

    static func layout(of source: TISInputSource) -> Data? {
        guard let value = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        return Unmanaged<CFData>.fromOpaque(value).takeUnretainedValue() as Data
    }

    /// Shortcuts follow the letter, not the position. On a French keyboard the
    /// US position of Q types A, and the shortcut would do something else.
    static func keyCode(typing letter: Character, in layout: Data) -> CGKeyCode? {
        layout.withUnsafeBytes { bytes -> CGKeyCode? in
            guard let table = bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return nil }
            return (0..<CGKeyCode(128)).first { code in
                var dead: UInt32 = 0, length = 0
                var typed = [UniChar](repeating: 0, count: 4)
                // Some layouts change with Command held, so look it up that way.
                let status = UCKeyTranslate(table, code, UInt16(kUCKeyActionDown), UInt32(cmdKey >> 8) & 0xFF,
                                            UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysMask),
                                            &dead, typed.count, &length, &typed)
                return status == noErr && String(utf16CodeUnits: typed, count: length) == String(letter)
            }
        }
    }
}
