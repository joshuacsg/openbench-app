import CoreAudio
import Foundation
import os

private final class FakeHAL: MicrophoneHAL {
    struct State {
        var connected = true
        var current: UInt32 = 10
        var changes: [UInt32] = []
        var writes: [Data] = []
        var reject: UInt8?
        var failSelect = false
        var switchDuringOpen = false
        var previousExists = true
    }
    let state = OSAllocatedUnfairLock(initialState: State())
    var snapshot: State { state.withLock { $0 } }
    func microphone() -> UInt32? { snapshot.connected ? 20 : nil }
    func resolve(_ uid: String) -> UInt32? { uid == "original" && snapshot.previousExists ? 10 : nil }
    func uid(of device: UInt32) -> String? {
        device == 20 ? "com.joshiee.fastport.microphone.input" : "original"
    }
    func alive(_ device: UInt32) -> Bool { true }
    func defaultInput() -> UInt32? { snapshot.current }
    func select(_ device: UInt32) -> OSStatus {
        state.withLock {
            if $0.failSelect { return -1 }
            $0.changes.append(device)
            $0.current = device
            return noErr
        }
    }
    func write(_ packet: Data, to device: UInt32) -> OSStatus {
        precondition(device == 20)
        return state.withLock {
            $0.writes.append(packet)
            if packet.first == 1 && $0.switchDuringOpen { $0.current = 30 }
            return packet.first == $0.reject ? -1 : noErr
        }
    }
}

@main
struct HostTests {
    @MainActor static func main() async throws {
        let hal = FakeHAL()
        let output = MicrophoneOutput(hal: hal)
        let pcm = Data(repeating: 23, count: 4800)
        output.push(pcm)
        precondition(hal.snapshot.writes.isEmpty)
        try output.start(useAsDefault: false)
        output.push(Data())
        output.push(Data(count: 1))
        output.push(Data(count: 4802))
        output.push(pcm)
        for _ in 0..<50 where hal.snapshot.writes.count < 2 {
            try await Task.sleep(for: .milliseconds(2))
        }
        output.stop()
        output.stop()
        output.push(pcm)
        let packets = hal.snapshot.writes
        precondition(packets.map { $0.first! } == [1, 2, 3])
        precondition(packets[0].count == 17 && packets[1].dropFirst(17) == pcm)
        precondition(packets.allSatisfy { $0.prefix(17).dropFirst() == packets[0].dropFirst() })
        precondition(hal.snapshot.changes.isEmpty && output.previousInputRestored == nil && !output.isDefaultInput)

        try output.start(useAsDefault: true)
        precondition(hal.snapshot.current == 20 && output.previousInputRestored == false && output.isDefaultInput)
        precondition(output.stop() && output.previousInputRestored == true)
        precondition(hal.snapshot.changes == [20, 10])
        try output.start(useAsDefault: true)
        hal.state.withLock { $0.current = 30 }
        // Someone picked another input meanwhile. Kept, but not the previous one.
        precondition(!output.stop() && output.previousInputRestored == false)
        precondition(hal.snapshot.current == 30)
        hal.state.withLock { $0.current = 10; $0.previousExists = false }
        try output.start(useAsDefault: true)
        precondition(!output.stop() && output.isDefaultInput)
        precondition(hal.snapshot.current == 20)
        let changes = hal.snapshot.changes
        try output.start(useAsDefault: true)
        output.stop()
        precondition(hal.snapshot.changes == changes)
        hal.state.withLock { $0.current = 10; $0.previousExists = true; $0.switchDuringOpen = true }
        do { try output.start(useAsDefault: true); fatalError("startup race ignored") } catch {}
        precondition(hal.snapshot.current == 30 && hal.snapshot.changes == changes)
        hal.state.withLock { $0.switchDuringOpen = false }
        hal.state.withLock { $0.current = 10; $0.previousExists = true; $0.failSelect = true }
        do { try output.start(useAsDefault: true); fatalError("selection failure ignored") } catch {}
        precondition(hal.snapshot.writes.last?.first == 3)
        hal.state.withLock { $0.failSelect = false; $0.reject = 1 }
        do { try output.start(useAsDefault: true); fatalError("open failure ignored") } catch {}
        precondition(hal.snapshot.current == 10)
        hal.state.withLock { $0.reject = 2 }
        var losses = 0
        output.onDeviceLost = { losses += 1 }
        try output.start(useAsDefault: true)
        output.push(pcm)
        for _ in 0..<50 where losses == 0 { try await Task.sleep(for: .milliseconds(5)) }
        precondition(losses == 1 && hal.snapshot.current == 10)
        hal.state.withLock { $0.reject = nil }
        try output.start(useAsDefault: false)
        hal.state.withLock { $0.connected = false }
        try await Task.sleep(for: .seconds(1))
        precondition(losses == 2 && !output.isInstalled)
        do { try output.start(useAsDefault: false); fatalError("missing device ignored") } catch {}
        print("PASS host framing, opt-in, restoration, failed start, failed write and loss")
    }
}
