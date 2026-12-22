import CoreGraphics
import Foundation

enum RemoteCheckStep: String, Codable, CaseIterable, Sendable {
    case connection, companion, picture, tap, word
}

enum RemoteCheckOutcome: String, Codable, Sendable { case passed, failed, notChecked }

/// Why a step did not pass. Typed, so the phone words it in its own language.
enum RemoteCheckReason: String, Codable, Sendable {
    case noVideo, codeNotSeen, wrongCode
    case filterUnavailable, nothingArrived, missedTarget, wrongWord, noWord
    /// The step could not be judged: nothing proves the event came from the engine,
    /// macOS switched the filter off, or the target or keyboard was not ours to test.
    case unattributed, filterDisabled, covered, secureInput, engineMissing
    case connectionLost, routeChanged, companionUnavailable, windowClosed

    /// Nil where the shared wording would claim more than the check found out.
    var stage: FailureStage? {
        switch self {
        case .noVideo, .codeNotSeen: .picture
        case .filterUnavailable, .nothingArrived: .input
        case .connectionLost: .connection
        case .companionUnavailable: .companion
        default: nil
        }
    }
}

enum RemoteCheckRepair: String, Codable, Sendable {
    case screenRecording, accessibility, vpn, port, reconnect, tapTarget, uncover, secureInput, reopen, restartStream
}

/// The test window inside the streamed display, as fractions of its size.
struct RemoteCheckRegion: Codable, Equatable, Sendable {
    var x, y, width, height: Double

    init?(window: CGRect, display: CGRect) {
        guard display.width > 0, display.height > 0, display.contains(window) else { return nil }
        x = (window.minX - display.minX) / display.width
        y = (window.minY - display.minY) / display.height
        width = window.width / display.width
        height = window.height / display.height
    }

    var valid: Bool {
        x >= 0 && y >= 0 && width > 0.01 && height > 0.01 && x + width <= 1.0001 && y + height <= 1.0001
    }

    /// A point in the cropped picture, as a pixel of the streamed picture.
    func pixel(_ point: CGPoint, in size: CGSize, canvas: CGSize) -> (x: Int32, y: Int32)? {
        guard size.width > 0, size.height > 0, canvas.width > 0, canvas.height > 0,
              CGRect(origin: .zero, size: size).contains(point) else { return nil }
        return (Int32(((x + width * point.x / size.width) * canvas.width).rounded()),
                Int32(((y + height * point.y / size.height) * canvas.height).rounded()))
    }
}

struct RemoteCheckPower: Codable, Equatable, Sendable {
    var onBattery: Bool
    var percent: Int?
    /// Zero means never. Nil means the setting could not be read.
    var idleSleepMinutes: Int?
    var hasLid: Bool
}

/// Feature channel `remote-check`.
enum RemoteCheckRequest: Codable, Equatable, Sendable {
    case query
    case begin(displayID: UInt32)
    /// Nil means no code was visible.
    case choose(code: String?)
    case arm(step: RemoteCheckStep)
    case cancel
}

enum RemoteCheckEvent: Codable, Equatable, Sendable {
    case opened
    case closed
    case picture(options: [String], attempt: Int, region: RemoteCheckRegion?)
    case armed(step: RemoteCheckStep, word: String?, attempt: Int)
    case result(step: RemoteCheckStep, outcome: RemoteCheckOutcome, reason: RemoteCheckReason?)
    case power(RemoteCheckPower)
}

enum RemoteCheck {
    static let feature = "remote-check"
    static let words = ["river", "maple", "stone", "cloud", "lemon", "tiger", "piano", "candle", "garden", "window"]
}

/// Fixed geometry. The Mac judges a tap against this target, so nothing about it
/// depends on a layout pass.
enum RemoteCheckLayout {
    static let size = CGSize(width: 420, height: 320)
    static let targetCentre = CGPoint(x: 210, y: 176)
    static let targetRadius: CGFloat = 46

    /// AppKit measures up from the primary screen's bottom edge, events down
    /// from its top edge.
    static func flip(_ rect: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    static func target(content: CGRect) -> CGRect {
        CGRect(x: content.minX + targetCentre.x - targetRadius, y: content.minY + targetCentre.y - targetRadius,
               width: targetRadius * 2, height: targetRadius * 2)
    }
}

/// What the phone knows about one check. It records what the Mac decided and
/// can only lower an outcome, never raise one.
struct RemoteCheckRun: Equatable, Sendable {
    let route: ConnectionRoute
    private(set) var outcomes: [RemoteCheckStep: RemoteCheckOutcome] = [:]
    private(set) var current: RemoteCheckStep? = .connection
    private(set) var reason: RemoteCheckReason?
    private(set) var failure: RemoteCheckStep?

    init(route: ConnectionRoute) { self.route = route }

    var finished: Bool { current == nil }
    var passed: Bool { finished && RemoteCheckStep.allCases.allSatisfy { outcomes[$0] == .passed } }

    func outcome(_ step: RemoteCheckStep) -> RemoteCheckOutcome? {
        outcomes[step] ?? (finished ? .notChecked : nil)
    }

    /// Only the step in progress can end. The route has to be the one the check
    /// started on.
    mutating func end(_ step: RemoteCheckStep, _ outcome: RemoteCheckOutcome, reason: RemoteCheckReason? = nil,
                      route now: ConnectionRoute?) {
        guard current == step else { return }
        guard now == route else { return stop(.routeChanged) }
        outcomes[step] = outcome
        guard outcome == .passed else {
            (self.reason, failure, current) = (reason, step, nil)
            return
        }
        let steps = RemoteCheckStep.allCases
        let next = steps.index(after: steps.firstIndex(of: step)!)
        current = next < steps.endIndex ? steps[next] : nil
    }

    /// The connection, its route or the paired link went away.
    mutating func stop(_ reason: RemoteCheckReason) {
        guard let step = current else { return }
        outcomes[step] = .failed
        (self.reason, failure, current) = (reason, step, nil)
    }

    /// At most one repair, for the first step that did not pass.
    var repair: RemoteCheckRepair? {
        guard let failure, let reason else { return nil }
        return Self.repair(failure, reason, route)
    }

    static func repair(_ step: RemoteCheckStep, _ reason: RemoteCheckReason, _ route: ConnectionRoute) -> RemoteCheckRepair {
        switch reason {
        case .noVideo, .codeNotSeen, .wrongCode: .screenRecording
        case .filterUnavailable, .nothingArrived: .accessibility
        case .missedTarget: .tapTarget
        case .wrongWord, .noWord, .unattributed, .filterDisabled, .engineMissing: .restartStream
        case .covered: .uncover
        case .secureInput: .secureInput
        case .connectionLost, .routeChanged: route.kind == .vpn ? .vpn : .reconnect
        case .companionUnavailable: .port
        case .windowClosed: .reopen
        }
    }
}

struct RemoteCheckResult: Codable, Equatable, Sendable {
    var mac: String
    var route: ConnectionRoute
    var date: Date
    var outcomes: [RemoteCheckStep: RemoteCheckOutcome]
    var failure: RemoteCheckStep?
    var reason: RemoteCheckReason?

    /// Nil until the check has ended.
    init?(mac: String, run: RemoteCheckRun, date: Date = .now) {
        guard run.finished else { return nil }
        self.mac = mac
        self.date = date
        route = run.route
        outcomes = Dictionary(uniqueKeysWithValues: RemoteCheckStep.allCases.map { ($0, run.outcome($0) ?? .notChecked) })
        failure = run.failure
        reason = run.reason
    }

    var outcome: RemoteCheckOutcome {
        if RemoteCheckStep.allCases.allSatisfy({ outcomes[$0] == .passed }) { return .passed }
        return failure.flatMap { outcomes[$0] } ?? .notChecked
    }

    func isStale(at now: Date = .now) -> Bool { now.timeIntervalSince(date) >= 24 * 60 * 60 }
}

/// One line of the history: a kind of route and the newest result on it.
struct RemoteCheckRow: Equatable, Identifiable, Sendable {
    let kind: ConnectionRoute.Kind
    let underlay: ConnectionRoute.Underlay
    let result: RemoteCheckResult?
    var id: String { "\(kind.rawValue).\(underlay.rawValue)" }
}

/// Finished checks only. The key is the Mac, its address and the route.
struct RemoteCheckStore {
    static let key = "remoteCheck.v1"
    static let limit = 60
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var results: [RemoteCheckResult] {
        defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([RemoteCheckResult].self, from: $0) } ?? []
    }

    func save(_ result: RemoteCheckResult) {
        var all = results.filter { $0.mac != result.mac || $0.route != result.route }
        all.append(result)
        all.sort { $0.date > $1.date }
        // Changing addresses on one network must not push out the only VPN result.
        var seen = Set<[String]>()
        let shown = all.filter { seen.insert([$0.mac, Self.row($0.route)]).inserted }
        let kept = shown + all.filter { !shown.contains($0) }
        if let data = try? JSONEncoder().encode(Array(kept.prefix(Self.limit))) { defaults.set(data, forKey: Self.key) }
    }

    /// Only a VPN hides which network is below it.
    private static func row(_ route: ConnectionRoute) -> String {
        route.kind == .vpn ? "vpn.\(route.underlay.rawValue)" : route.kind.rawValue
    }

    /// The routes worth checking before a trip are always listed. Any other
    /// route appears only once it has a result, under its own name.
    func rows(mac: String) -> [RemoteCheckRow] {
        let own = results.filter { $0.mac == mac }
        func row(_ kind: ConnectionRoute.Kind, _ underlay: ConnectionRoute.Underlay) -> RemoteCheckRow {
            let id = Self.row(ConnectionRoute(kind: kind, underlay: underlay))
            return RemoteCheckRow(kind: kind, underlay: underlay,
                                  result: own.filter { Self.row($0.route) == id }.max { $0.date < $1.date })
        }
        let others = [row(.cellular, .cellular), row(.vpn, .unknown), row(.loopback, .unknown), row(.unknown, .unknown)]
        return [row(.localNetwork, .wifi), row(.vpn, .wifi), row(.vpn, .cellular)] + others.filter { $0.result != nil }
    }
}
