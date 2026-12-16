// ServiceBrowser.swift — Bonjour discovery for _flux._udp.local.
//
// Uses Network.framework's NWBrowser (the platform-native mDNS path).
// The handoff doc says: "Use NWBrowser, not the Rust flux-transport
// discovery module." The Rust module is for the host side and CLI
// benchmarks; the native client uses the OS API.

import Foundation
import Network
import Combine

/// A discovered flux host on the local network.
public struct FluxHost: Identifiable, Hashable {
    public let id: String        // Bonjour instance name
    public let name: String      // human-readable (instance name)
    public let pixelPort: UInt16
    public let penPort: UInt16
    public let version: String
    public let certSHA256: String
    public let endpoint: NWEndpoint
    public var nickname: String?
    public var displayName: String { nickname ?? name }
}

/// Browses the local network for flux hosts advertising
/// `_flux._udp.local.`. Publishes discovered hosts via Combine.
@MainActor
public final class ServiceBrowser: ObservableObject {
    public enum Phase: Equatable { case idle, starting, browsing, unavailable }
    @Published public private(set) var phase: Phase = .idle
    @Published public private(set) var hosts: [FluxHost] = []

    private var browser: NWBrowser?

    public init() {}

    public func start() {
        guard browser == nil else { return }
        phase = .starting
        let params = NWParameters()
        let browser = NWBrowser(
            for: .bonjour(type: "_flux._udp", domain: nil),
            using: params
        )
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            Task { @MainActor in
                guard let self, let browser, self.browser === browser else { return }
                self.handleResults(results)
            }
        }
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            Task { @MainActor in
                guard let self, let browser, self.browser === browser else { return }
                switch state {
                case .ready: self.phase = .browsing
                case .waiting, .failed:
                    self.hosts = []
                    self.phase = .unavailable
                default: break
                }
            }
        }
        browser.start(queue: .main)
    }

    public func refresh() {
        stop()
        start()
    }

    public func stop() {
        browser?.cancel()
        browser = nil
        phase = .idle
        hosts = []
    }

    private func handleResults(_ results: Set<NWBrowser.Result>) {
        var found: [FluxHost] = []
        var seen = Set<String>()
        for result in results {
            guard case .service(let name, _, _, _) = result.endpoint else { continue }
            // TXT record may or may not be present — accept either way.
            var dict: [String: String] = [:]
            if case .bonjour(let txt) = result.metadata {
                dict = txt.dictionary
            }
            let pixel = UInt16(dict["pixel_port"] ?? "") ?? 9000
            let pen = UInt16(dict["pen_port"] ?? "") ?? 9001
            guard pixel != 0, pen != 0, seen.insert(name).inserted else { continue }
            let host = FluxHost(
                id: name,
                name: name,
                pixelPort: pixel,
                penPort: pen,
                version: dict["version"] ?? "unknown",
                certSHA256: dict["cert_sha256"] ?? "",
                endpoint: result.endpoint
            )
            found.append(host)
        }
        hosts = found.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

// NWTXTRecord convenience extension.
private extension NWTXTRecord {
    /// Read TXT record entries into a plain dictionary.
    /// NWTXTRecord supports String subscript natively.
    var dictionary: [String: String] {
        var d: [String: String] = [:]
        for key in ["version", "pixel_port", "pen_port", "cert_sha256"] {
            if let val = self[key] {
                d[key] = val
            }
        }
        return d
    }
}
