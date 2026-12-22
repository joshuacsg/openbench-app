#if os(iOS) || PAIRING_FORM_TESTS
import Foundation
import Network

extension CompanionKey {
    /// Use the same identity when Network adds a route interface to a connected host.
    /// Link-local addresses are only unique within their interface.
    static func viewerAccount(address: String) -> String {
        PairingAddress(address)?.account ?? "viewer.invalid"
    }

    static func viewerAddress(_ address: String) -> String? {
        PairingAddress(address)?.host
    }

    /// The address as its account knows it, so that one route has one spelling.
    static func routeAddress(_ address: String) -> String? {
        PairingAddress(address)?.route
    }

    // A directed broadcast depends on the subnet. Check configured interface
    // broadcasts at confirmation time, without guessing a /24 for VPN addresses.
    static func isViewerBroadcast(_ address: String) -> Bool {
        guard case .ipv4(let ip) = NWEndpoint.Host(address) else { return false }
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return false }
        defer { freeifaddrs(first) }
        for item in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = item.pointee
            guard interface.ifa_flags & UInt32(IFF_BROADCAST) != 0,
                  let destination = interface.ifa_dstaddr,
                  destination.pointee.sa_family == AF_INET else { continue }
            var broadcast = destination.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                $0.pointee.sin_addr
            }
            if withUnsafeBytes(of: &broadcast, { ip.rawValue.elementsEqual($0) }) { return true }
        }
        return false
    }
}

private struct PairingAddress {
    let host: String
    /// Without the interface, unless the address means nothing without it.
    let route: String
    var account: String { "viewer." + route }

    init?(_ input: String) {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 80,
              text.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        if text.hasPrefix("["), text.hasSuffix("]"), text.contains(":") {
            text = String(text.dropFirst().dropLast())
        }

        let parts = text.split(separator: "%", omittingEmptySubsequences: false)
        guard parts.count <= 2, let literal = parts.first, !literal.isEmpty else { return nil }
        var scope = ""
        if parts.count == 2 {
            // Network may silently discard an unknown zone or translate an index to a name.
            guard let interface = NWEndpoint.Host(text).interface,
                  parts[1] == interface.name || parts[1] == String(interface.index) else { return nil }
            scope = "%" + interface.name
        }

        let ip: String
        let linkLocal: Bool
        let v6 = IPv6Address(String(literal))
        if literal.contains("."), let tail = literal.split(separator: ":").last {
            // Network also accepts ambiguous shorthand and leading zeros in dotted quads.
            guard let dotted = IPv4Address(String(tail)),
                  dotted.rawValue.map(String.init).joined(separator: ".") == tail else { return nil }
        }
        if let v6, !v6.isIPv4Mapped {
            // Exclude deprecated IPv4-compatible addresses as well as :: and ::1.
            guard !v6.isMulticast, !v6.rawValue.prefix(12).allSatisfy({ $0 == 0 }) else { return nil }
            ip = String(describing: NWEndpoint.Host.ipv6(v6))
            linkLocal = v6.isLinkLocal
        } else {
            // NWEndpoint.Host presents mapped IPv6 as IPv4. Apply the same exclusions.
            guard let v4 = v6?.asIPv4 ?? IPv4Address(String(literal)) else { return nil }
            let bytes = v4.rawValue
            ip = bytes.map(String.init).joined(separator: ".")
            // Reject 0/8, loopback, multicast, reserved space and limited broadcast.
            guard v6 != nil || ip == literal,
                  bytes[0] > 0, bytes[0] != 127, bytes[0] < 224 else { return nil }
            linkLocal = v4.isLinkLocal
        }
        host = ip + scope
        route = linkLocal ? host : ip
    }
}
#endif

#if os(iOS)
import AVFoundation
import SwiftUI
import VisionKit

private enum PairingSave: Sendable {
    case broadcast, privateName, confirmReplacement, failed, saved

    @MainActor
    static func commit(key: CompanionKey, ip: PairingAddress, name: String, replace: Bool) async -> Self {
        guard !name.contains(key.data.base64EncodedString()), !name.contains("FP1|") else { return .privateName }
        // A new key replaces the old one at every address of the same Mac.
        let copies = replace ? ViewerPairings.saved.copies(of: ip.account) : []
        let result = await Task.detached { () -> Self in
            guard !CompanionKey.isViewerBroadcast(ip.host) else { return .broadcast }
            if !replace, CompanionKey.load(account: ip.account) != nil { return .confirmReplacement }
            return key.save(account: ip.account) ? .saved : .failed
        }.value
        if result == .saved {
            for account in copies { _ = key.save(account: account) }
            SavedHostsStore.shared.add(name: ip.host, host: ip.host, pixelPort: 9000, penPort: 9001,
                                       nickname: name, connected: false)
            SavedHostsStore.shared.refresh()
        }
        return result
    }
}

@MainActor
struct MacPairingView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = SavedHostsStore.shared
    @State private var code = ""
    @State private var key: CompanionKey?
    @State private var address = ""
    @State private var name = ""
    @State private var error: String?
    @State private var scanning = false
    @State private var cameraReady = false
    @State private var saving = false
    @State private var replacing = false
    @State private var paired = false
    @FocusState private var focused: Field?

    private enum Field { case code, address, name }

    var body: some View {
        NavigationStack {
            Group {
                if paired {
                    success
                } else if scanning {
                    scanner
                } else if key != nil {
                    review
                } else {
                    entry
                }
            }
            .navigationTitle(scanning ? "Scan QR Code" : key != nil ? "Confirm Mac" : "Pair Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !paired {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(scanning ? "Back" : "Cancel") {
                            if scanning { stopScanner() } else { dismiss() }
                        }
                        .disabled(saving)
                    }
                }
            }
        }
        .interactiveDismissDisabled(saving)
        .onDisappear {
            code = ""
            key = nil
        }
    }

    private var entry: some View {
        Form {
            Section {
                VStack(spacing: 12) {
                    Image(systemName: "laptopcomputer.and.iphone")
                        .font(.system(size: 42)).foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    Text("Get a code from your Mac").font(.headline)
                    Text("Turn off Streaming on your Mac. In the menu bar, choose **Pair iPhone or iPad…**, then **Show pairing code**.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                if DataScannerViewController.isSupported {
                    Button {
                        focused = nil
                        code = ""
                        error = nil
                        scanning = true
                    } label: {
                        Label("Scan QR Code", systemImage: "qrcode.viewfinder")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                }
            }
            Section {
                HStack {
                    SecureField("Pairing code", text: $code)
                        .focused($focused, equals: .code)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.asciiCapable)
                        .submitLabel(.continue)
                        .onSubmit { accept(code) }
                        .onChange(of: code) { error = nil }
                        .privacySensitive()
                    PasteButton(payloadType: String.self) { values in
                        if let value = values.first { code = value }
                    }
                    .labelStyle(.iconOnly)
                }
                Button("Review Mac") { accept(code) }.disabled(code.isEmpty)
            } header: {
                Text("Enter code manually")
            } footer: {
                Text("On your Mac, expand “Enter code manually” and copy the full code. Keep it private.")
            }
            errorSection
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private var scanner: some View {
        ZStack {
            if cameraReady {
                PairingScanner { value in
                    stopScanner()
                    if let value { accept(value) } else { cameraUnavailable() }
                }
            } else {
                ProgressView("Preparing camera…")
            }
        }
        .safeAreaInset(edge: .bottom) {
            Button("Enter Code Manually") {
                stopScanner()
                focused = .code
            }
            .buttonStyle(.bordered).padding()
        }
        .task {
            let allowed = await AVCaptureDevice.requestAccess(for: .video)
            guard !Task.isCancelled else { return }
            if allowed && DataScannerViewController.isAvailable {
                cameraReady = true
            } else {
                cameraUnavailable()
            }
        }
    }

    private func stopScanner() {
        scanning = false
        cameraReady = false
    }

    private func cameraUnavailable() {
        stopScanner()
        error = String(localized: "Camera unavailable. Paste or type the code from your Mac.")
    }

    private func accept(_ value: String) {
        guard let parsed = CompanionKey.parse(value) else {
            focused = nil
            error = String(localized: "Unrecognized code. Use the full pairing code shown on your Mac.")
            return
        }
        code = ""
        error = nil
        key = parsed.key
        address = CompanionKey.viewerAddress(parsed.address) ?? ""
        name = savedIPs.first { $0.host == address }?.nickname ?? ""
        focused = address.isEmpty ? .address : nil
    }

    private var savedIPs: [SavedHost] {
        var seen = Set<String>()
        return store.hosts.compactMap { saved in
            guard let ip = CompanionKey.viewerAddress(saved.host), seen.insert(ip).inserted else { return nil }
            var entry = saved
            entry.host = ip
            return entry
        }
    }

    private var review: some View {
        Form {
            Section {
                Label("Code recognized", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text("Check that this address belongs to your Mac. You can change it to the Mac’s LAN or VPN address.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Section {
                if !savedIPs.isEmpty {
                    Menu {
                        ForEach(savedIPs) { saved in
                            Button {
                                address = saved.host
                                name = saved.nickname ?? ""
                                focused = nil
                            } label: {
                                Text(verbatim: saved.displayName)
                                Text(verbatim: saved.host)
                            }
                        }
                    } label: {
                        Label("Use a Saved Address", systemImage: "list.bullet")
                    }
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text("IP address").font(.caption).foregroundStyle(.secondary)
                    TextField("IPv4 or IPv6 address", text: $address)
                        .focused($focused, equals: .address)
                        .keyboardType(.asciiCapable)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.next)
                        .onSubmit { focused = .name }
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text("Mac name").font(.caption).foregroundStyle(.secondary)
                    TextField("Mac name (optional)", text: $name)
                        .focused($focused, equals: .name)
                        .submitLabel(.done)
                }
            } header: {
                Text("Saved host")
            } footer: {
                if CompanionKey.viewerAddress(address) == nil {
                    Text("Enter your Mac’s IPv4 or IPv6 address. Leave out the port and use the IP instead of a hostname.")
                }
            }
            errorSection
            Section {
                Button {
                    pair()
                } label: {
                    if saving {
                        ProgressView().frame(maxWidth: .infinity)
                    } else {
                        Label("Pair Mac", systemImage: "lock.fill").frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(CompanionKey.viewerAddress(address) == nil)
                Button("Use a Different Code") {
                    key = nil
                    error = nil
                    name = ""
                    address = ""
                    focused = nil
                }
            } footer: {
                Text("The key is saved in Keychain on this device. You choose when to connect.")
            }
        }
        .disabled(saving)
        .onChange(of: address) { error = nil }
        .onChange(of: name) { error = nil }
        .scrollDismissesKeyboard(.interactively)
        .alert("Replace existing pairing?", isPresented: $replacing) {
            Button("Replace Pairing", role: .destructive) { pair(replace: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This will overwrite the pairing key for \(address) on this device.")
        }
    }

    @ViewBuilder private var errorSection: some View {
        if let error {
            Section {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
            }
        }
    }

    private func pair(replace: Bool = false) {
        guard !saving, let key, let ip = PairingAddress(address) else { return }
        focused = nil
        saving = true
        error = nil
        address = ip.host
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            defer { saving = false }
            switch await PairingSave.commit(key: key, ip: ip, name: title, replace: replace) {
            case .confirmReplacement:
                replacing = true
            case .broadcast:
                error = String(localized: "This is a network broadcast address. Enter the IP address of your Mac.")
            case .privateName:
                error = String(localized: "Keep the pairing code out of the Mac name.")
            case .failed:
                error = String(localized: "Couldn’t save the pairing key. Unlock this device and try again.")
            case .saved:
                self.key = nil
                paired = true
            }
        }
    }

    private var success: some View {
        ContentUnavailableView {
            Label("Mac Paired", systemImage: "checkmark.circle.fill")
                .symbolRenderingMode(.hierarchical).foregroundStyle(.green)
        } description: {
            Text("Turn on Streaming on your Mac, then select the saved host at \(address) in the host list.")
        } actions: {
            Button("Done") { dismiss() }.buttonStyle(.borderedProminent)
        }
    }
}

private struct PairingScanner: UIViewControllerRepresentable {
    let finish: (String?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finish: finish) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        Task { @MainActor [weak scanner] in
            guard let scanner, scanner.delegate != nil else { return }
            do { try scanner.startScanning() }
            catch { context.coordinator.complete(scanner, nil) }
        }
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.delegate = nil
        scanner.stopScanning()
    }

    @MainActor final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private let finish: (String?) -> Void
        init(finish: @escaping (String?) -> Void) { self.finish = finish }

        func complete(_ scanner: DataScannerViewController, _ value: String?) {
            guard scanner.delegate != nil else { return }
            scanner.delegate = nil
            scanner.stopScanning()
            finish(value)
        }

        func dataScanner(_ scanner: DataScannerViewController, didAdd addedItems: [RecognizedItem],
                         allItems: [RecognizedItem]) {
            for case .barcode(let barcode) in addedItems {
                complete(scanner, barcode.payloadStringValue ?? "")
                return
            }
        }

        func dataScanner(_ scanner: DataScannerViewController,
                         becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            complete(scanner, nil)
        }
    }
}
#endif
