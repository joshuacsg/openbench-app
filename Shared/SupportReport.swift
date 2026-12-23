import Foundation
import Network

/// Every reason the report can name. An error's own text is never kept: it can
/// contain a host name or an address.
enum FailureReason: Codable, Equatable, Sendable {
    case timedOut, noTrafficAfterResume, stoppedResponding, noPicture, cancelled, ended, trustPending
    case companionOffline, companionBusy, missingCertificate
    case wrongMac, unprovenMac, pairingRequired
    case tls(Int32), posix(Int32), dns(Int32)
    case unknown

    /// `message` is only compared with the session's own reasons.
    init(message: String, error: NWError?) {
        switch message {
        case ConnectionFacts.timedOut: self = .timedOut
        case ConnectionFacts.noTrafficAfterResume: self = .noTrafficAfterResume
        case ConnectionFacts.stoppedResponding: self = .stoppedResponding
        case ConnectionFacts.cancelled: self = .cancelled
        case ConnectionFacts.ended: self = .ended
        case ConnectionFacts.trustPending: self = .trustPending
        case ConnectionFacts.wrongMac: self = .wrongMac
        case ConnectionFacts.unprovenMac: self = .unprovenMac
        case ConnectionFacts.pairingRequired: self = .pairingRequired
        default: self = error.map(Self.init(error:)) ?? .unknown
        }
    }

    init(error: NWError) {
        switch error {
        case .posix(let code): self = .posix(code.rawValue)
        case .tls(let status): self = .tls(status)
        case .dns(let code): self = .dns(code)
        default: self = .unknown
        }
    }

    /// Stays in English in every language, so support can read any report.
    var code: String {
        switch self {
        case .timedOut: "timed-out"
        case .noTrafficAfterResume: "no-traffic-after-resume"
        case .stoppedResponding: "stopped-responding"
        case .noPicture: "no-picture"
        case .cancelled: "cancelled"
        case .ended: "ended"
        case .trustPending: "trust-pending"
        case .companionOffline: "companion-offline"
        case .companionBusy: "companion-busy"
        case .missingCertificate: "missing-certificate"
        case .wrongMac: "wrong-mac"
        case .unprovenMac: "unproven-mac"
        case .pairingRequired: "pairing-required"
        case .tls(let status): "tls \(status)"
        case .posix(let code): "posix \(code)"
        case .dns(let code): "dns \(code)"
        case .unknown: "unknown"
        }
    }

    var stage: FailureStage {
        switch self {
        case .timedOut, .dns: .network
        case .posix(let code):
            [ENETDOWN, ENETUNREACH, ENETRESET, EHOSTDOWN, EHOSTUNREACH, ETIMEDOUT].contains(code) ? .network : .connection
        case .tls, .trustPending, .missingCertificate, .wrongMac, .unprovenMac, .pairingRequired: .identity
        case .noPicture: .picture
        case .companionOffline, .companionBusy: .companion
        case .noTrafficAfterResume, .stoppedResponding, .cancelled, .ended, .unknown: .connection
        }
    }
}

/// The last failure, as codes and numbers. No field can hold text.
struct FailureRecord: Codable, Equatable, Sendable {
    enum Connected: String, Codable, Sendable {
        case never, under10 = "under-10", from10To60 = "10-to-60", over60 = "over-60"

        init(seconds: Double?) {
            switch seconds {
            case nil: self = .never
            case let value? where value < 10: self = .under10
            case let value? where value <= 60: self = .from10To60
            default: self = .over60
            }
        }
    }

    var reason: FailureReason
    var attempts: Int
    var route: ConnectionRoute.Kind
    var videoReady: Bool
    /// The Mac's Accessibility permission, not proof that input works. Nil when
    /// the paired link could not say.
    var inputAllowed: Bool?
    var companionReady: Bool
    var connected: Connected
    /// Whole hours since 1970, UTC.
    var hour: Int

    var stage: FailureStage { reason.stage }

    func explanation(bundle: Bundle = .main) -> String {
        reason == .unknown
            ? String(localized: "The connection failed for a reason FastPort doesn’t recognise.", bundle: bundle)
            : stage.explanation(bundle: bundle)
    }
}

/// One failure, kept until the person clears it.
struct FailureStore {
    static let key = "support.lastFailure.v1"
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var last: FailureRecord? {
        defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(FailureRecord.self, from: $0) }
    }

    func save(_ record: FailureRecord) {
        if let data = try? JSONEncoder().encode(record) { defaults.set(data, forKey: Self.key) }
    }

    func clear() { defaults.removeObject(forKey: Self.key) }
}

/// Facts about this app and device. A version that isn't up to three numbers
/// is left out.
struct SupportApp: Equatable, Sendable {
    enum Device: String, Sendable { case iPhone, iPad, mac = "Mac" }
    enum Language: String, CaseIterable, Sendable {
        case en, es, de, fr, hi, it, ja, ptBR = "pt-BR", zhHans = "zh-Hans", other
    }

    let version: String
    let build: String
    let system: String
    let device: Device
    let language: Language

    init(version: String?, build: String?, system: OperatingSystemVersion, device: Device, language: String?) {
        self.version = Self.number(version)
        self.build = Self.number(build)
        self.system = "\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)"
        self.device = device
        self.language = language.flatMap(Language.init(rawValue:)) ?? .other
    }

    init(bundle: Bundle = .main, device: Device) {
        self.init(version: bundle.infoDictionary?["CFBundleShortVersionString"] as? String,
                  build: bundle.infoDictionary?["CFBundleVersion"] as? String,
                  system: ProcessInfo.processInfo.operatingSystemVersion, device: device,
                  language: bundle.preferredLocalizations.first)
    }

    private static func number(_ text: String?) -> String {
        guard let text, (1...20).contains(text.count), text.filter({ $0 == "." }).count <= 2,
              text.allSatisfy({ $0 == "." || ($0.isASCII && $0.isNumber) }) else { return "unknown" }
        return text
    }
}

struct SupportLine: Identifiable, Equatable, Sendable {
    enum ID: String, CaseIterable, Sendable {
        case summary, stage, reason, attempts, route, video, input, companion, connected, hour
        case app, system, device, language
    }

    let id: ID
    let text: String
}

/// The allowlist. A field that is not listed here cannot reach a report.
enum SupportReport {
    static func lines(_ record: FailureRecord, app: SupportApp, bundle: Bundle = .main) -> [SupportLine] {
        SupportLine.ID.allCases.map { id in
            let (label, value) = field(id, record, app, bundle)
            return SupportLine(id: id, text: "\(label): \(value)")
        }
    }

    /// The preview, the copy and the share are all this string.
    static func text(_ lines: [SupportLine], without removed: Set<SupportLine.ID> = []) -> String {
        lines.filter { !removed.contains($0.id) }.map(\.text).joined(separator: "\n")
    }

    private static func field(_ id: SupportLine.ID, _ record: FailureRecord, _ app: SupportApp,
                              _ bundle: Bundle) -> (String, String) {
        func flag(_ value: Bool?) -> String { value.map { $0 ? "yes" : "no" } ?? "unknown" }
        return switch id {
        case .summary: (String(localized: "What happened", bundle: bundle), record.explanation(bundle: bundle))
        case .stage: (String(localized: "Failed step", bundle: bundle), record.stage.rawValue)
        case .reason: (String(localized: "Reason code", bundle: bundle), record.reason.code)
        case .attempts: (String(localized: "Attempts", bundle: bundle), String(record.attempts))
        case .route: (String(localized: "Route type", bundle: bundle), route(record.route))
        case .video: (String(localized: "Video was ready", bundle: bundle), flag(record.videoReady))
        case .input: (String(localized: "Accessibility allowed on the Mac", bundle: bundle), flag(record.inputAllowed))
        case .companion: (String(localized: "Companion was ready", bundle: bundle), flag(record.companionReady))
        case .connected: (String(localized: "Seconds connected", bundle: bundle), record.connected.rawValue)
        case .hour: (String(localized: "Hour of the failure (UTC)", bundle: bundle), hour(record.hour))
        case .app: (String(localized: "App version", bundle: bundle), "\(app.version) (\(app.build))")
        case .system: (String(localized: "System version", bundle: bundle), app.system)
        case .device: (String(localized: "Device type", bundle: bundle), app.device.rawValue)
        case .language: (String(localized: "Language", bundle: bundle), app.language.rawValue)
        }
    }

    private static func route(_ kind: ConnectionRoute.Kind) -> String {
        switch kind {
        case .loopback: "loopback"
        case .localNetwork: "local"
        case .vpn: "vpn"
        case .cellular: "cellular"
        case .unknown: "unknown"
        }
    }

    static func hour(_ hours: Int) -> String {
        var style = Date.ISO8601FormatStyle(timeZone: .gmt)
        style = style.year().month().day().dateSeparator(.dash)
        let date = Date(timeIntervalSince1970: TimeInterval(hours) * 3600)
        let clock = ((hours % 24) + 24) % 24
        return "\(date.formatted(style)) \(clock < 10 ? "0" : "")\(clock):00"
    }
}
