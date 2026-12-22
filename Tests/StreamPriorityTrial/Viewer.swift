// Measures the three choices against a real engine. Run with
// Scripts/measure-stream-priority.sh. Appended to StreamSession.swift, so it
// drives the shipping transport, decoder, renderer and priority control.
import AppKit
import Combine

/// Everything the renderer, the decoder and the session said during one run.
private final class Record: @unchecked Sendable {
    private let lock = NSLock()
    private var shown: [TimeInterval] = [], decoded: [TimeInterval] = []
    private var sizes: [(time: TimeInterval, size: CGSize)] = []

    func show(_ time: TimeInterval) { lock.lock(); shown.append(time); lock.unlock() }
    func decode(_ size: CGSize) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        decoded.append(now)
        if sizes.last?.size != size { sizes.append((now, size)) }
        lock.unlock()
    }
    func take() -> (shown: [TimeInterval], decoded: [TimeInterval], sizes: [(time: TimeInterval, size: CGSize)]) {
        lock.lock()
        defer { lock.unlock() }
        return (shown, decoded, sizes)
    }
}

@main @MainActor
private enum StreamPriorityTrial {
    static func main() async throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 6, let port = UInt16(arguments[1]), let rate = Int(arguments[2]),
              let seconds = Double(arguments[4]), let runs = Int(arguments[5]) else {
            fatalError("usage: trial <port> <kbps> <out.csv> <seconds> <runs>")
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let csv = URL(fileURLWithPath: arguments[3])
        var rows = "kbps,run,choice,frames,presented_p50_ms,presented_p95_ms,presented_longest_ms,"
            + "decoded_p50_ms,decoded_p95_ms,decoded_longest_ms,size_changes,share_ge_1920,time_by_edge,settings_messages,load\n"
        for run in 1...runs {
            // A different order each time, so drift on this Mac doesn't favor one.
            let order = (0..<3).map { StreamPriority.allCases[($0 + run - 1) % 3] }
            for choice in order {
                rows += try await measure(choice, port: port, rate: rate, run: run, seconds: seconds) + "\n"
                try rows.write(to: csv, atomically: true, encoding: .utf8)
            }
        }
        exit(0)
    }

    static func measure(_ choice: StreamPriority, port: UInt16, rate: Int, run: Int, seconds: Double) async throws -> String {
        let defaults = UserDefaults.standard
        let user: [String: Int] = ["stream.fps": 30, "stream.bitrateKbps": 5_000, "stream.maxDimension": 1920]
        for (key, value) in user { defaults.set(value, forKey: key) }

        let record = Record(), session = StreamSession()
        guard let renderer = MetalRenderer() else { fatalError("no Metal device") }
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 96, height: 60),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        let view = NSView(frame: window.contentLayoutRect)
        view.wantsLayer = true
        window.contentView = view
        renderer.setFrame(view.bounds)
        view.layer?.addSublayer(renderer.metalLayer)
        window.orderFrontRegardless()
        defer { renderer.stop(); window.orderOut(nil); window.close() }

        renderer.onPresented = { [weak session] captureUs, time in
            record.show(time)
            session?.picturePresented(captureUs: captureUs, at: time)
        }
        session.onDecodedFrame = { [weak renderer] buffer, captureUs in
            record.decode(CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer)))
            renderer?.enqueue(buffer, captureUs: captureUs)
        }
        // The control as the app wires it. The Mac agrees at once: FastPort Host
        // isn't part of this measurement.
        let control = StreamPriorityControl(isTrial: true)
        var messages = 0
        control.use(tellMac: { [weak control] message in
            if message.active {
                Task { @MainActor in control?.answered(try? JSONEncoder().encode(message)) }
            }
            return true
        }, apply: { [weak session] settings in
            messages += 1
            session?.sendControl(.setStreamSettings(fps: settings.fps, bitrateKbps: settings.bitrateKbps,
                                                    maxDimension: settings.maxDimension))
        }, restore: { _, _ in })
        session.storesWelcome = { [weak control] in control?.welcome(fps: $0, maxDimension: $1) ?? true }
        let watching = session.$state.removeDuplicates().sink { [weak control] in
            if $0 == .connected { control?.connected() }
        }
        defer { watching.cancel() }

        session.connect(host: "127.0.0.1", port: port, penPort: port)
        try await wait("a picture") { session.hasVideoFrame }
        control.supportChanged(true)
        control.choose(choice)
        // Every choice gets the same time to settle after the same moment.
        try await Task.sleep(for: .seconds(10))
        let start = ProcessInfo.processInfo.systemUptime
        try await Task.sleep(for: .seconds(seconds))
        let end = ProcessInfo.processInfo.systemUptime
        let connected = session.state == .connected
        session.disconnect()
        let taken = record.take()
        guard connected else { print("run lost its connection"); exit(1) }

        // The engine echoed the preset in its Welcome. Nothing may be stored.
        for (key, value) in user { precondition(defaults.integer(forKey: key) == value, "\(key) was overwritten") }
        precondition(messages == (choice == .automatic ? 0 : 1), "\(messages) settings messages")

        func inside(_ times: [TimeInterval]) -> [TimeInterval] { times.filter { $0 >= start && $0 <= end } }
        func text(_ gaps: FrameGaps?) -> String {
            guard let gaps else { return "none,none,none" }
            return [gaps.p50, gaps.p95, gaps.longest].map { String(format: "%.1f", $0 * 1000) }.joined(separator: ",")
        }
        // Time at each size, sampled ten times a second.
        var byEdge: [Int: Int] = [:], samples = 0
        for time in stride(from: start, to: end, by: 0.1) {
            guard let size = taken.sizes.last(where: { $0.time <= time })?.size else { continue }
            byEdge[Int(max(size.width, size.height)), default: 0] += 1
            samples += 1
        }
        let large = byEdge.filter { $0.key >= 1920 }.values.reduce(0, +)
        let changes = taken.sizes.filter { $0.time > start && $0.time <= end }.count
        let edges = byEdge.sorted { $0.key > $1.key }
            .map { String(format: "%d:%.0f%%", $0.key, 100 * Double($0.value) / Double(max(samples, 1))) }.joined(separator: " ")
        let shown = inside(taken.shown), decoded = inside(taken.decoded)
        var load = 0.0
        getloadavg(&load, 1)
        let row = "\(rate),\(run),\(choice.rawValue),\(shown.count),\(text(FrameGaps(presented: shown))),"
            + "\(text(FrameGaps(presented: decoded))),\(changes),"
            + "\(String(format: "%.3f", Double(large) / Double(max(samples, 1)))),\(edges),\(messages),\(Int(load))"
        print(row)
        return row
    }

    static func wait(_ what: String, until done: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while !done() {
            guard ContinuousClock.now < deadline else { print("Timed out waiting for", what); exit(1) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
