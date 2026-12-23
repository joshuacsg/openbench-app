import Foundation
import Network

// Faults go in through the same initializers the app uses. Every report is then
// checked in all nine languages against made-up private values.
@main
private enum SupportReportTests {
    static let seeds = ["Quillon-MacBook", "Nadia’s studio", "10.71.44.209", "fd7a:115c:a1e0::77", "Invoice-Harrowgate.pdf",
                        "meet me at the pier", "FPX-PAIR-93KD"]
    static let app = SupportApp(version: "1.4.2", build: "318", system: OperatingSystemVersion(majorVersion: 18, minorVersion: 2, patchVersion: 1),
                                device: .iPhone, language: "de")

    static func record(_ reason: FailureReason, video: Bool = false, input: Bool? = nil, companion: Bool = false,
                       seconds: Double? = nil) -> FailureRecord {
        FailureRecord(reason: reason, attempts: 3, route: .vpn, videoReady: video, inputAllowed: input,
                      companionReady: companion, connected: .init(seconds: seconds), hour: 495_000)
    }

    static func bundles() throws -> [(String, Bundle)] {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("support-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        tool.arguments = ["xcstringstool", "compile", "Localizations/Localizable.xcstrings", "--output-directory", folder.path]
        try tool.run()
        tool.waitUntilExit()
        precondition(tool.terminationStatus == 0, "catalog did not compile")
        return ["en", "es", "de", "fr", "hi", "it", "ja", "pt-BR", "zh-Hans"].map { language in
            (language, Bundle(url: folder.appendingPathComponent("\(language).lproj"))!)
        }
    }

    static func main() throws {
        let languages = try bundles()
        let private_ = seeds.joined(separator: " ")
        // Refused, timed out, connected without a picture, companion identity.
        let faults: [(FailureReason, FailureStage, String)] = [
            (FailureReason(message: "refused by \(private_)", error: .posix(.ECONNREFUSED)), .connection, "posix 61"),
            (FailureReason(message: "Connection timed out", error: nil), .network, "timed-out"),
            (.noPicture, .picture, "no-picture"),
            (.missingCertificate, .identity, "missing-certificate"),
        ]
        precondition(Set(faults.map(\.1)).count == 4)
        for (reason, stage, code) in faults {
            precondition(reason.stage == stage && reason.code == code, "\(reason)")
            let lines = SupportReport.lines(record(reason), app: app)
            precondition(lines.contains { $0.id == .stage && $0.text == "Failed step: \(stage.rawValue)" })
            precondition(lines.contains { $0.id == .reason && $0.text == "Reason code: \(code)" })
        }

        // The session's own reasons, whatever language their wording is in. The
        // card shows the same text, so each needs a translation.
        let own: [(String, FailureStage, String)] = [
            (ConnectionFacts.timedOut, .network, "timed-out"),
            (ConnectionFacts.noTrafficAfterResume, .connection, "no-traffic-after-resume"),
            (ConnectionFacts.stoppedResponding, .connection, "stopped-responding"),
            (ConnectionFacts.cancelled, .connection, "cancelled"), (ConnectionFacts.ended, .connection, "ended"),
            (ConnectionFacts.trustPending, .identity, "trust-pending"),
            (ConnectionFacts.wrongMac, .identity, "wrong-mac"), (ConnectionFacts.unprovenMac, .identity, "unproven-mac"),
            (ConnectionFacts.pairingRequired, .identity, "pairing-required"),
        ]
        for (message, stage, code) in own {
            let reason = FailureReason(message: message, error: .tls(-9807))
            precondition(reason.code == code && reason.stage == stage, "\(reason) \(reason.stage)")
            for (language, bundle) in languages where language != "en" {
                precondition(bundle.localizedString(forKey: message, value: nil, table: nil) != message, "\(language): \(message)")
            }
        }

        // System text never becomes part of a reason, whatever it holds.
        let other = [FailureReason(message: private_, error: nil), FailureReason(message: private_, error: .tls(-9807)),
                     FailureReason(message: private_, error: .dns(-65554)), .companionBusy, .companionOffline, .ended]
        precondition(other[0] == .unknown && other[1] == .tls(-9807) && other[2] == .dns(-65554))
        var checked = 0
        for (language, bundle) in languages {
            for reason in faults.map(\.0) + other {
                // An app version is the only string read from outside. Poison it too.
                let poisoned = SupportApp(version: seeds[0], build: seeds[2] + " ", system: OperatingSystemVersion(),
                                          device: .iPad, language: seeds[5])
                for facts in [app, poisoned] {
                    let lines = SupportReport.lines(record(reason), app: facts, bundle: bundle)
                    let text = SupportReport.text(lines) + record(reason).explanation(bundle: bundle)
                    for seed in seeds { precondition(!text.contains(seed), "\(language): leaked \(seed)") }
                    precondition(lines.count == SupportLine.ID.allCases.count)
                    checked += 1
                }
            }
            let translated = SupportReport.lines(record(.noPicture), app: app, bundle: bundle)
            let english = SupportReport.lines(record(.noPicture), app: app, bundle: languages[0].1)
            precondition(language == "en" || translated.first != english.first, "\(language) is not translated")
            // Codes read the same in every language.
            precondition(translated[2].text.hasSuffix(": no-picture") && translated[1].text.hasSuffix(": picture"))
        }
        precondition(poison(version: seeds[2]) == "unknown" && poison(version: "2.10") == "2.10")
        precondition(poison(version: "1.0 (Quillon)") == "unknown")

        // Turning off a line removes that line and nothing else.
        let lines = SupportReport.lines(record(.noPicture, video: false, input: nil, companion: true, seconds: 34), app: app)
        let whole = SupportReport.text(lines)
        precondition(Array(whole.utf8) == Array(lines.map(\.text).joined(separator: "\n").utf8))
        for line in lines {
            let shorter = SupportReport.text(lines, without: [line.id]).components(separatedBy: "\n")
            precondition(shorter == lines.filter { $0 != line }.map(\.text), "\(line.id)")
        }
        precondition(SupportReport.text(lines, without: Set(SupportLine.ID.allCases)).isEmpty)
        precondition(whole.contains("Seconds connected: 10-to-60") && whole.contains("Accessibility allowed on the Mac: unknown") &&
                     whole.contains("Companion was ready: yes") && whole.contains("Attempts: 3") &&
                     whole.contains("Route type: vpn") && whole.contains("App version: 1.4.2 (318)"))
        precondition(SupportReport.hour(495_000) == "2026-06-21 00:00" && SupportReport.hour(495_013) == "2026-06-21 13:00",
                     SupportReport.hour(495_000))
        for (seconds, range) in [(nil, FailureRecord.Connected.never), (9.9, .under10), (10, .from10To60), (60, .from10To60), (61, .over60)] as [(Double?, _)] {
            precondition(FailureRecord.Connected(seconds: seconds) == range)
        }

        // The stored record survives a new store and holds codes only.
        let name = "support-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        FailureStore(defaults: defaults).save(record(faults[0].0, video: true, input: true))
        let raw = String(decoding: defaults.data(forKey: FailureStore.key)!, as: UTF8.self)
        for seed in seeds { precondition(!raw.contains(seed)) }
        precondition(FailureStore(defaults: defaults).last == record(faults[0].0, video: true, input: true))
        FailureStore(defaults: defaults).clear()
        precondition(FailureStore(defaults: defaults).last == nil)
        print("Support report passed: 4 faults, \(checked) reports in \(languages.count) languages, 0 of \(seeds.count) private values, \(lines.count) single-line removals")
    }

    static func poison(version: String) -> String {
        SupportApp(version: version, build: nil, system: OperatingSystemVersion(), device: .mac, language: nil).version
    }
}
