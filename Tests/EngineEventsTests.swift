import Darwin
import Foundation

/// Lines copied from a real flux-host log, with documentation addresses.
/// `colored` is what the subscriber writes to a pipe: see `Format<Full>` in
/// tracing-subscriber, confirmed with `flux-host serve` redirected to a file.
private func colored(_ line: String) -> String {
    let e = "\u{1B}"
    var parts = line.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
    parts[0] = "\(e)[2m\(parts[0])\(e)[0m"           // timestamp
    let level = parts[1].isEmpty ? 2 : 1              // " INFO" is padded
    parts[level] = "\(e)[32m\(level == 2 ? " " : "")\(parts[level])\(e)[0m"
    if level == 2 { parts.remove(at: 1) }
    return parts.map { part in
        if part.hasPrefix("viewer{id=") {
            let id = part.filter(\.isNumber)
            return "\(e)[1mviewer\(e)[0m\(e)[1m{\(e)[0m\(e)[3mid\(e)[0m\(e)[2m=\(e)[0m\(id)\(e)[1m}\(e)[0m\(e)[2m:\(e)[0m"
        }
        guard !part.contains("{"), let equals = part.firstIndex(of: "=") else { return part }
        return "\(e)[3m\(part[..<equals])\(e)[0m\(e)[2m=\(e)[0m\(part[part.index(after: equals)...])"
    }.joined(separator: " ")
}

private func connected(_ viewers: Int) -> String {
    "2026-12-16T06:34:07.240177Z  INFO flux_host: pixel client connected — starting encoder remote=192.0.2.7:50651 viewers=\(viewers)"
}
private func started(_ id: Int) -> String {
    "2026-12-16T06:34:07.672757Z  INFO viewer{id=\(id)}: flux_stream::mac: sent Welcome datagram frame_w=1920 frame_h=1240"
}
private let endings = [
    " INFO viewer{id=#}: flux_stream::mac: pixel connection closed — ending session",
    " INFO viewer{id=#}: flux_stream::mac: pixel frame send failed — client likely disconnected",
    " INFO viewer{id=#}: flux_stream::mac: pixel keyframe send failed — client likely disconnected",
    " WARN viewer{id=#}: flux_stream::mac: encode_capture_loop ended error=no displays",
]
private func ended(_ id: Int, _ kind: Int = 0) -> String {
    "2026-12-16T06:35:05.272493Z " + endings[kind].replacingOccurrences(of: "#", with: "\(id)")
}
private let stats = #"2026-12-22T03:06:20.447678Z  INFO flux_host: stream stats (last 5s) fps=50 mbps="12.3" total_frames=40917"#
private let settings = "2026-12-16T06:34:07.672773Z  INFO viewer{id=1}: flux_stream::mac: effective stream settings fps=30 bitrate_kbps=30000 max_dimension_px=1920"
private let unnamedEnd = "2026-12-16T06:35:05.272493Z  WARN flux_host: pixel stream ended error=timed out"

@main
struct EngineEventsTests {
    static func count(_ lines: [String]) -> EngineViewers.Count {
        var viewers = EngineViewers()
        for line in lines { EngineEvent.parse(line).forEach { viewers.apply($0) } }
        return viewers.count
    }

    static func main() async throws {
        // Every byte boundary, colored, with the em dash and the box around it.
        let script = ["  pixel listen   : 0.0.0.0:9000", "  pen   listen   : 0.0.0.0:9001",
                      "  ⚠  macOS Accessibility permission is REQUIRED for the pen",
                      colored(connected(1)), colored(started(1)), colored(settings), colored(stats), colored(ended(1))]
        let expected: [EngineEvent] = [
            .listening(9000), .penListening(9001), .connected(viewers: 1), .viewer(1), .viewer(1),
            .settings(fps: 30, bitrateKbps: 30_000, maxDimension: 1920), .stats(fps: 50, mbps: 12.3), .ended(viewer: 1)
        ]
        let bytes = Data((script.joined(separator: "\n") + "\n").utf8)
        for cut in 0...bytes.count {
            var reader = EngineLines()
            let lines = reader.append(bytes.prefix(cut)) + reader.append(bytes.dropFirst(cut))
            precondition(lines.count == script.count && !lines.joined().contains("\u{1B}"))
            precondition(lines.flatMap(EngineEvent.parse) == expected, "split at \(cut)")
            precondition(reader.finish() == nil)
        }
        var slow = EngineLines()
        precondition(bytes.flatMap { slow.append(Data([$0])) }.flatMap(EngineEvent.parse) == expected)
        // Without a newline the last line waits for the exit.
        _ = slow.append(Data(ended(4).utf8))
        precondition(slow.finish().map(EngineEvent.parse) == [.ended(viewer: 4)] && slow.finish() == nil)

        // Plain text as well (NO_COLOR), and values with or without quotes.
        precondition(EngineEvent.parse(stats) == [.stats(fps: 50, mbps: 12.3)])
        precondition(EngineEvent.parse(stats.replacingOccurrences(of: "\"", with: "")) == [.stats(fps: 50, mbps: 12.3)])
        for line in ["  bonjour      _flux._udp.local. (instance: flux-host)",
                     "2026-12-16T06:34:03.122915Z  INFO flux_transport::discovery: advertising flux service fullname=flux-host._flux._udp.local. pixel_port=9000 pen_port=9001"] {
            precondition(EngineEvent.parse(line) == [.advertising])
        }
        for line in ["", "flux-host stream  (production end-to-end)",
                     "2026-12-16T06:34:07.265137Z  INFO flux_host: pen/clipboard client connected remote=192.0.2.7:51329",
                     "2026-12-16T06:34:07.240152Z  INFO flux_transport::loopback: client connected remote=192.0.2.7:50651"] {
            precondition(EngineEvent.parse(line).isEmpty, line)
        }

        // Each ending clears the badge, once per viewer.
        for kind in endings.indices {
            precondition(count([connected(1), started(1)]) == .connected(1))
            precondition(count([connected(1), started(1), ended(1, kind)]) == .none)
            precondition(count([connected(1), ended(1, kind)]) == .none, "ended before its first line")
            let two = [connected(1), started(1), connected(2), started(2)]
            precondition(count(two) == .connected(2))
            precondition(count(two + [ended(1, kind)]) == .connected(1))
            precondition(count(two + [ended(1, kind), ended(1), started(1)]) == .connected(1), "decremented twice")
            precondition(count(two + [ended(1, kind), ended(2, kind)]) == .none)
        }
        // A quick redial is counted while the old slot is still held.
        precondition(count([connected(1), started(1), ended(1), connected(2), started(2)]) == .connected(1))
        precondition(count([connected(1), started(1), ended(1), connected(2), started(2), ended(2)]) == .none)
        // The engine says only one is left: the newest.
        precondition(count([connected(1), started(1), connected(1), started(2)]) == .connected(1))
        // Two connections logged out of order. The first one is still talking.
        precondition(count([connected(2), started(2), connected(1), started(1), started(2)]) == .connected(2))
        // An end without a name, with more than one candidate, is not "none".
        precondition(count([connected(1), started(1), unnamedEnd]) == .none)
        let doubtful = [connected(1), started(1), connected(2), started(2), unnamedEnd]
        precondition(count(doubtful) == .uncertain(atMost: 2))
        precondition(count(doubtful + [ended(2)]) == .uncertain(atMost: 1))
        precondition(count(doubtful + [ended(2), ended(1)]) == .none)
        precondition(count(doubtful + [connected(1)]) == .connected(1))

        // SIGTERM and SIGINT are both ignored, so only SIGKILL ends it.
        let stubborn = Process()
        stubborn.executableURL = URL(fileURLWithPath: "/bin/sh")
        stubborn.arguments = ["-c", "trap '' TERM INT; echo ready; while :; do sleep 0.05; done"]
        let pipe = Pipe()
        stubborn.standardOutput = pipe
        try stubborn.run()
        _ = pipe.fileHandleForReading.availableData
        let start = ContinuousClock.now
        EngineProcess.end(stubborn)
        try await Task.sleep(for: .seconds(1))
        precondition(stubborn.isRunning, "the fixture must survive SIGTERM")
        while stubborn.isRunning, start.duration(to: .now) < .seconds(5) { try await Task.sleep(for: .milliseconds(20)) }
        precondition(!stubborn.isRunning && stubborn.terminationReason == .uncaughtSignal
                     && stubborn.terminationStatus == SIGKILL && start.duration(to: .now) < .seconds(3))
        print("Engine lines passed (\(bytes.count + 1) split points, \(endings.count) endings, SIGKILL)")
    }
}
