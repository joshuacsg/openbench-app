import Foundation

/// Pipe reads end anywhere, including inside a UTF-8 character. Decode only
/// complete lines.
struct EngineLines {
    // A line this long is not a log line. Don't let it grow without bound.
    static let limit = 256 * 1024
    private var partial = Data()

    mutating func append(_ data: Data) -> [String] {
        partial.append(data)
        var lines: [String] = []
        while let end = partial.firstIndex(of: 0x0A) {
            lines.append(Self.text(partial[partial.startIndex..<end]))
            partial = Data(partial[partial.index(after: end)...])
        }
        if partial.count > Self.limit { partial = Data() }
        return lines
    }

    /// The engine can exit in the middle of a line.
    mutating func finish() -> String? {
        defer { partial = Data() }
        return partial.isEmpty ? nil : Self.text(partial)
    }

    /// The tracing subscriber colors its output on a pipe too.
    private static func text(_ bytes: Data) -> String {
        String(decoding: bytes, as: UTF8.self)
            .replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
    }
}

/// The flux-host log lines the menu depends on. The formats come from
/// `run_stream` in flux-host and `stream_pixel_session` in flux-stream.
enum EngineEvent: Equatable {
    case listening(UInt16?)
    case penListening(UInt16?)
    case advertising
    case connected(viewers: Int?)
    /// Any other line logged inside one viewer's span.
    case viewer(UInt64)
    /// `nil` when the line doesn't say which viewer.
    case ended(viewer: UInt64?)
    case stats(fps: Int, mbps: Double)
    case settings(fps: UInt32?, bitrateKbps: UInt32?, maxDimension: UInt32?)

    /// Can return several, because the settings line also names its viewer.
    static func parse(_ line: String) -> [EngineEvent] {
        let viewer = viewerID(in: line)
        if let viewer, endings.contains(where: line.contains) { return [.ended(viewer: viewer)] }
        var events: [EngineEvent] = viewer.map { [.viewer($0)] } ?? []
        if line.contains("stream stats (last 5s)") {
            events.append(.stats(fps: field("fps", in: line).flatMap { Int($0) } ?? 0,
                                 mbps: field("mbps", in: line).flatMap { Double($0) } ?? 0))
        } else if line.contains("pixel client connected") {
            events.append(.connected(viewers: field("viewers", in: line).flatMap { Int($0) }))
        } else if line.contains("effective stream settings") {
            func number(_ name: String) -> UInt32? { field(name, in: line).flatMap { UInt32($0) } }
            events.append(.settings(fps: number("fps"), bitrateKbps: number("bitrate_kbps"),
                                    maxDimension: number("max_dimension_px")))
        } else if viewer == nil, line.contains("pixel stream ended") {
            events.append(.ended(viewer: nil))
        } else if line.hasPrefix("  pixel listen") {
            events.append(.listening(port(in: line)))
        } else if line.hasPrefix("  pen   listen") {
            events.append(.penListening(port(in: line)))
        } else if line.hasPrefix("  bonjour") || line.contains("advertising flux service") {
            events.append(.advertising)
        }
        return events
    }

    /// Every way a session's send loop finishes. The last one is the capture
    /// side failing, which closes the channel the send loop waits on.
    private static let endings = ["pixel connection closed", "pixel frame send failed",
                                  "pixel keyframe send failed", "encode_capture_loop ended"]

    /// The span prefix, `viewer{id=3}: `, before the target and the message.
    private static func viewerID(in line: String) -> UInt64? {
        guard let match = line.range(of: #" viewer\{id=\d+\}: "#, options: .regularExpression) else { return nil }
        return UInt64(line[match].filter(\.isNumber))
    }

    /// `name=value`. String values are quoted, so mbps arrives as `mbps="12.3"`.
    static func field(_ name: String, in line: String) -> Substring? {
        guard let start = line.range(of: " \(name)=")?.upperBound else { return nil }
        let value = line[start...]
        if value.hasPrefix("\"") { return value.dropFirst().prefix { $0 != "\"" } }
        return value.prefix { $0 != " " }
    }

    /// `  pixel listen   : 0.0.0.0:9000`
    private static func port(in line: String) -> UInt16? {
        line.split(separator: ":").last.flatMap { UInt16($0.trimmingCharacters(in: .whitespaces)) }
    }
}

/// Which viewers the engine is serving. Several can watch at once, so one
/// viewer's end says nothing about the others.
struct EngineViewers: Equatable {
    enum Count: Equatable {
        case none
        case connected(Int)
        /// Someone left and the engine didn't say who. Never call this empty.
        case uncertain(atMost: Int)
    }

    private var live = Set<UInt64>()
    private var ended = Set<UInt64>()
    /// Connected, but no line has carried the new viewer's id yet.
    private var unnamed = 0
    private var doubt = 0

    private var most: Int { live.count + unnamed }
    var count: Count {
        most == 0 ? .none : doubt > 0 ? .uncertain(atMost: most) : .connected(most)
    }

    mutating func apply(_ event: EngineEvent) {
        switch event {
        case .connected(let slots):
            unnamed += 1
            // `viewers` counts the engine's slots, which outlive a session by
            // a moment, so it is only ever an upper bound.
            guard let slots, slots > 0, most > slots else { return }
            if slots == 1 {
                live = []
                unnamed = 1
                doubt = 0
            } else { doubt = max(doubt, most - slots) }
        case .viewer(let id):
            // The encoder thread can log a little after its session ended.
            guard !ended.contains(id), live.insert(id).inserted else { return }
            unnamed = max(0, unnamed - 1)
        case .ended(let id?):
            guard ended.insert(id).inserted else { return }
            if live.remove(id) == nil { unnamed = max(0, unnamed - 1) }
            doubt = min(doubt, most)
        case .ended(nil):
            if most <= 1 { (live, unnamed, doubt) = ([], 0, 0) } else { doubt = min(most, doubt + 1) }
        default: break
        }
    }
}
