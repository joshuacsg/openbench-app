// Files over the paired link. Nothing here opens a port: every message is a
// payload of an optional feature, so both ends already hold the pairing key.
import CryptoKit
import Foundation

enum FileTransfer {
    /// A feature payload may be 64 KiB after JSON and base64.
    static let chunk = 32 * 1024
    /// The link closes at 24 queued sends and also carries audio and heartbeats.
    static let window = 4
    static let saveLimit: Int64 = 50 * 1024 * 1024
    static let fetchLimit: Int64 = 500 * 1024 * 1024
    static let digestSize = SHA256.byteCount

    static func digest(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }
}

// MARK: - Phone to Mac

enum FileSaveRequest: Codable, Equatable, Sendable {
    /// Always first. A viewer from before feature packets closes the link when
    /// it gets one, so the Mac stays silent until the viewer has used the feature.
    case hello
    case offer(id: UUID, name: String, size: Int64, sha256: Data)
    case chunk(id: UUID, offset: Int64, bytes: Data)
    case finish(id: UUID)
    case cancel(id: UUID)
    /// Repeats the description, so a Mac that lost its journal can look for the file itself.
    case query(id: UUID, name: String, size: Int64, sha256: Data)
}

enum FileSaveReply: Codable, Equatable, Sendable {
    /// No name means the Mac's owner has not allowed saving.
    case folder(name: String?, usable: Bool)
    case accept(id: UUID)
    case ack(id: UUID, offset: Int64)
    case receipt(id: UUID, state: FileReceipt, name: String?, reason: FileSaveFailure?)
}

enum FileReceipt: String, Codable, Sendable { case saved, notSaved, unknown }

enum FileSaveFailure: String, Codable, Sendable, Error {
    case off, folder, space, damaged, busy, tooLarge, conflict, disconnected, stopped, failed
    /// The Mac's owner turned on View only.
    case blocked

    init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .failed
    }
}

// MARK: - Mac to phone

struct FileOffer: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    let name: String
    /// Uniform type identifier. The phone names it in its own language.
    let type: String
    let size: Int64
    let modified: Date
    /// Seconds left, because the two clocks may disagree.
    let lifetime: Double
}

enum FileFetchRequest: Codable, Equatable, Sendable {
    /// Always first, as in FileSaveRequest.
    case hello
    case request
    case confirm(id: UUID)
    case ack(id: UUID, offset: Int64)
    case cancel(id: UUID)
}

enum FileFetchReply: Codable, Equatable, Sendable {
    case available(finder: Bool)
    case offer(FileOffer)
    case refused(FileRefusal)
    case chunk(id: UUID, offset: Int64, bytes: Data)
    case finish(id: UUID, sha256: Data)
    case aborted(id: UUID, reason: FileRefusal)
}

enum FileRefusal: String, Codable, Sendable, Error {
    case off, nothingSelected, severalSelected, unsupported, notDownloaded, tooLarge
    case permission, selectionChanged, changed, expired, busy, missing, ended, stopped, unreadable
    /// The Mac's owner turned on View only.
    case blocked
    // Raised on the phone only.
    case disconnected, damaged, space

    init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unreadable
    }
}

// MARK: - Shared job

enum SharedJobRequest: Codable, Equatable, Sendable {
    /// Always first, as in FileSaveRequest.
    case refresh
    case requestFile(id: UUID)
    case showWindow(id: UUID)

    /// Changes something on the Mac, so it needs a Mac that takes input.
    var acts: Bool { if case .showWindow = self { true } else { false } }
}

enum SharedJobReply: Codable, Equatable, Sendable {
    case job(SharedJobStatus)
    case ended(id: UUID?)
    case windowResult(id: UUID, shown: Bool)
}

/// What the file looks like now. Nothing here says the job finished, except a
/// report the job itself sent.
struct SharedJobStatus: Codable, Equatable, Sendable {
    enum Report: String, Codable, Sendable { case finished, failed }
    enum File: String, Codable, Sendable { case none, removed, ready, refused, unavailable }

    let id: UUID
    let label: String
    let fileName: String
    var file: File
    var size: Int64?
    var modified: Date?
    /// Seconds since the last change by the Mac's own clock.
    var quiet: Double?
    var report: Report?
    var reportedAt: Date?
    var changedAfterReport = false
    var hasWindow = false
    /// Seconds of sharing left.
    var remaining: Double
}

// MARK: - Flow control

/// Which bytes may be sent next. Starts with one chunk in flight and widens
/// only while acknowledgements come back quickly, so shared audio on the same
/// ordered link never waits behind a long queue.
struct FileSendWindow {
    let size: Int64
    private(set) var sent: Int64 = 0
    private(set) var acknowledged: Int64 = 0
    private(set) var limit = 1
    private var inFlight: [(end: Int64, at: ContinuousClock.Instant)] = []

    init(size: Int64) { self.size = size }

    var complete: Bool { acknowledged == size }

    mutating func next(now: ContinuousClock.Instant = .now) -> Range<Int64>? {
        guard sent < size, inFlight.count < limit else { return nil }
        let range = sent..<min(size, sent + Int64(FileTransfer.chunk))
        sent = range.upperBound
        inFlight.append((sent, now))
        return range
    }

    /// False for an offset that was never sent, or was already acknowledged.
    mutating func acknowledge(_ offset: Int64, now: ContinuousClock.Instant = .now) -> Bool {
        guard let first = inFlight.first, first.end == offset else { return false }
        inFlight.removeFirst()
        acknowledged = offset
        let quick = first.at.duration(to: now) < .milliseconds(250)
        limit = quick ? min(FileTransfer.window, limit + 1) : max(1, limit - 1)
        return true
    }
}

// MARK: - Names

/// A name from the other device is only ever a label. It never carries a path.
enum SafeFileName {
    static let maxBytes = 255

    static func clean(_ raw: String) -> String {
        // Scalars, not Characters: "/" plus a combining mark is one Character.
        let last = raw.unicodeScalars.split(separator: "/").last ?? "".unicodeScalars[...]
        var kept = String.UnicodeScalarView()
        for scalar in last where allowed(scalar) {
            if kept.isEmpty, scalar == "." || scalar.properties.isWhitespace { continue }
            kept.append(scalar)
        }
        let name = String(kept).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? "File" : fit(name, suffix: "")
    }

    /// "Report.pdf", then "Report 2.pdf". Never longer than the file system allows.
    static func numbered(_ name: String, _ number: Int) -> String {
        number < 2 ? name : fit(name, suffix: " \(number)")
    }

    private static func allowed(_ scalar: Unicode.Scalar) -> Bool {
        if scalar == ":" { return false }
        switch scalar.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator: return false
        // Direction overrides can disguise an extension. Joiners are needed by scripts and emoji.
        case .format: return scalar == "\u{200C}" || scalar == "\u{200D}"
        default: return true
        }
    }

    private static func fit(_ name: String, suffix: String) -> String {
        var stem = name
        var tail = suffix
        if let dot = name.lastIndex(of: "."), dot != name.startIndex {
            let extended = name[dot...]
            if (2...33).contains(extended.utf8.count), !extended.contains(where: \.isWhitespace) {
                stem = String(name[..<dot])
                tail += extended
            }
        }
        while stem.utf8.count + tail.utf8.count > maxBytes { stem.unicodeScalars.removeLast() }
        return stem + tail
    }
}
