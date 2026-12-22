import CoreGraphics
import Foundation

/// Stands in for the Mac's buttons and keys. No event is posted.
@MainActor
private final class FakeMac {
    var buttons: Set<UInt8> = []
    var keys: Set<CGKeyCode> = []
    var released: [String] = []

    var input: HeldInput {
        HeldInput(isButtonDown: { self.buttons.contains($0) }, isKeyDown: { self.keys.contains($0) },
                  releaseButton: { self.buttons.remove($0); self.released.append("button \($0)") },
                  releaseKey: { self.keys.remove($0); self.released.append("key \($0)") })
    }
}

@MainActor
private final class Peer {
    var leases: [InputLease] = []
    var supported = true
}

@main
private enum InputLeaseTests {
    @MainActor static func main() async throws {
        try await lapse()
        try await renewalAndRelease()
        try await lostRelease()
        try await detach()
        try await controlBlocked()
        rejectsUnknownInput()
        eventShapes()
        try await sender()
        print("InputLease checks passed")
    }

    static func payload(_ buttons: [UInt8] = [], _ keys: [String] = []) -> Data {
        try! JSONEncoder().encode(InputLease(buttons: buttons, keys: keys))
    }

    @MainActor static func lapse() async throws {
        let mac = FakeMac()
        // Someone at the Mac holds the right button and A. The viewer never listed them.
        mac.buttons = [0, 1]
        mac.keys = [56, 58, 0]
        let host = InputLeaseHost(input: mac.input)
        host.receive(payload([0, 2], ["Shift", "Alt", "ArrowLeft"]))
        let start = ContinuousClock.now
        try await Task.sleep(for: .milliseconds(1_300))
        precondition(mac.released.isEmpty, "Released a live lease")
        while mac.released.isEmpty {
            precondition(ContinuousClock.now - start < .milliseconds(1_750), "The lease did not lapse in time")
            try await Task.sleep(for: .milliseconds(5))
        }
        let elapsed = ContinuousClock.now - start
        precondition(mac.released == ["button 0", "key 56", "key 58"], "\(mac.released)")
        precondition(mac.buttons == [1] && mac.keys == [0], "Released input the viewer did not hold")
        // The same input goes down again at the Mac. A lapsed lease must not touch it.
        mac.buttons.insert(0)
        try await Task.sleep(for: .milliseconds(1_700))
        host.detached()
        precondition(mac.released.count == 3, "Released more than once")
        print("Lapsed lease released only its own held input, once, after \(elapsed)")
    }

    @MainActor static func renewalAndRelease() async throws {
        let mac = FakeMac()
        mac.buttons = [0]
        let host = InputLeaseHost(input: mac.input, lifetime: .milliseconds(400))
        for _ in 0..<8 {
            host.receive(payload([0]))
            try await Task.sleep(for: .milliseconds(100))
        }
        precondition(mac.released.isEmpty, "Released during renewals")
        // The stream's own release arrives a little later than the empty lease.
        host.receive(payload())
        try await Task.sleep(for: .milliseconds(150))
        mac.buttons = []
        try await Task.sleep(for: .milliseconds(700))
        host.detached()
        precondition(mac.released.isEmpty, "Released what the stream had released")
        print("Renewed and cleanly ended leases release nothing")
    }

    /// The stream's datagrams are lost, and this link is not.
    @MainActor static func lostRelease() async throws {
        let mac = FakeMac()
        mac.buttons = [0, 1]
        mac.keys = [0, 56]
        let host = InputLeaseHost(input: mac.input)
        host.receive(payload([0], ["Shift", "a"]))
        let start = ContinuousClock.now
        host.receive(payload())
        try await Task.sleep(for: .milliseconds(400))
        precondition(mac.released.isEmpty, "Did not wait for the stream")
        while mac.released.count < 3 {
            precondition(ContinuousClock.now - start < .milliseconds(1_000), "An empty lease left input down: \(mac.released)")
            try await Task.sleep(for: .milliseconds(5))
        }
        let elapsed = ContinuousClock.now - start
        precondition(mac.released == ["button 0", "key 0", "key 56"] && mac.buttons == [1], "\(mac.released)")

        // One of two is let go. The other stays, and a new press is not cut short.
        mac.buttons = [0]
        mac.keys = [56]
        mac.released = []
        host.receive(payload([0], ["Shift"]))
        host.receive(payload([], ["Shift"]))
        try await Task.sleep(for: .milliseconds(250))
        host.receive(payload([0], ["Shift"]))
        try await Task.sleep(for: .milliseconds(700))
        precondition(mac.released.isEmpty, "Ended a new press: \(mac.released)")
        host.receive(payload([0]))
        try await Task.sleep(for: .milliseconds(800))
        precondition(mac.released == ["key 56"] && mac.buttons == [0])
        // The viewer leaves inside the grace period.
        host.receive(payload())
        host.detached()
        precondition(mac.released == ["key 56", "button 0"])
        try await Task.sleep(for: .milliseconds(700))
        precondition(mac.released.count == 2, "Released twice")
        print("A release that never arrived is made up for \(elapsed) after the lease let go")
    }

    @MainActor static func detach() async throws {
        let mac = FakeMac()
        mac.buttons = [0]
        mac.keys = [0, 55, 58]
        let host = InputLeaseHost(input: mac.input, lifetime: .milliseconds(200))
        host.receive(payload([0], ["Meta", "Alt", "a"]))
        host.detached()
        // Order matters: a drop with Option held must still see Option.
        precondition(mac.released == ["button 0", "key 0", "key 55", "key 58"], "\(mac.released)")
        host.detached()
        try await Task.sleep(for: .milliseconds(350))
        precondition(mac.released.count == 4)
        print("A lost link releases at once")
    }

    /// View only: the engine lets go by itself. After that the owner may press
    /// the same button, and nothing here may end their drag.
    @MainActor static func controlBlocked() async throws {
        let mac = FakeMac()
        mac.buttons = [0]
        mac.keys = [56]
        let host = InputLeaseHost(input: mac.input, lifetime: .milliseconds(200), grace: .milliseconds(100))
        host.receive(payload([0], ["Shift"]))
        host.receive(payload([0])) // Shift is in its grace period.
        host.controlBlocked()
        try await Task.sleep(for: .milliseconds(400))
        host.detached()
        precondition(mac.released.isEmpty && mac.buttons == [0] && mac.keys == [56], "\(mac.released)")
        print("View only drops the lease without touching the owner's input")
    }

    @MainActor static func rejectsUnknownInput() {
        let mac = FakeMac()
        mac.buttons = [0, 1, 2, 9]
        mac.keys = Set(0..<128)
        let host = InputLeaseHost(input: mac.input)
        host.receive(Data("nonsense".utf8))
        host.receive(payload([0, 1, 2, 9]))
        host.receive(payload([], Array(repeating: "a", count: 17)))
        host.detached()
        precondition(mac.released.isEmpty, "Accepted an oversized lease")
        host.receive(payload([9], ["MissionControl", "", "é", "漢字"]))
        host.detached()
        precondition(mac.released.isEmpty, "\(mac.released)")
        // Every key a viewer can hold has a code.
        let names = ["Enter", "Tab", "Backspace", "Delete", "Escape", "ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown",
                     "Home", "End", "PageUp", "PageDown", "Shift", "Control", "Alt", "Meta", " "]
            + (1...12).map { "F\($0)" } + (33...126).map { String(UnicodeScalar($0)!) }
        for name in names { precondition(InputLeaseHost.keyCode(name) != nil, "No key code for \(name)") }
        print("Unknown and oversized leases are refused, \(names.count) key names map")
    }

    /// Built and inspected, never posted.
    @MainActor static func eventShapes() {
        let types: [CGEventType] = [.leftMouseUp, .rightMouseUp, .otherMouseUp]
        for button in UInt8(0)...2 {
            let event = HeldInput.buttonUp(button, at: CGPoint(x: 12, y: 34))!
            precondition(event.type == types[Int(button)] && event.location == CGPoint(x: 12, y: 34))
            precondition(event.getIntegerValueField(.mouseEventButtonNumber) == Int64(button))
        }
        let letter = HeldInput.keyUp(12)!
        precondition(letter.type == .keyUp && letter.getIntegerValueField(.keyboardEventKeycode) == 12 && letter.flags.isEmpty)
        let shift = HeldInput.keyUp(56)!
        precondition(shift.getIntegerValueField(.keyboardEventKeycode) == 56 && !shift.flags.contains(.maskShift),
                     "Shift would stay down")
        print("Release events name the right button and key")
    }

    @MainActor static func sender() async throws {
        let manager = InputManager()
        manager.sendControl = { _ in }
        let peer = Peer()
        let sender = InputLeaseSender()
        sender.start(held: { InputLease(buttons: manager.buttonsDown.sorted(), keys: manager.keysDown.keys.sorted()) },
                     send: { if peer.supported { peer.leases.append($0) }; return peer.supported })
        manager.tapHostAction("ArrowLeft")
        try await Task.sleep(for: .milliseconds(600))
        precondition(peer.leases.isEmpty, "A tap or an idle viewer sent a lease")
        manager.mouseButton(0, pressed: true)
        manager.keyDown("Shift")
        try await Task.sleep(for: .milliseconds(1_100))
        precondition((2...5).contains(peer.leases.count) && peer.leases.allSatisfy { $0 == InputLease(buttons: [0], keys: ["Shift"]) })
        manager.releaseHeld()
        precondition(manager.buttonsDown.isEmpty && manager.keysDown.isEmpty)
        let held = peer.leases.count
        try await Task.sleep(for: .milliseconds(800))
        precondition(peer.leases.count == held + 1 && peer.leases.last == InputLease(), "Expected one empty lease")
        // An older host never lists the feature.
        peer.supported = false
        manager.mouseButton(0, pressed: true)
        try await Task.sleep(for: .milliseconds(400))
        precondition(peer.leases.count == held + 1)
        sender.stop()
        peer.supported = true
        try await Task.sleep(for: .milliseconds(400))
        precondition(peer.leases.count == held + 1, "Kept sending after stop")
        print("The viewer renews only while something is held and ends with one empty lease")
    }
}
