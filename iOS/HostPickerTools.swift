import Foundation
import Network

/// The port controls are separate. A pasted URL or host:port must not be
/// silently interpreted as a DNS name or cause a connection to the wrong port.
struct ManualHostAddress {
    let address: String
    let pixel: UInt16
    let pen: UInt16

    init?(_ input: String, pixel: String, pen: String) {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 255,
              !text.contains(where: \.isWhitespace), !text.contains("|"),
              text.rangeOfCharacter(from: CharacterSet(charactersIn: "/?#@\\").union(.controlCharacters)) == nil,
              let pixel = Self.port(pixel), let pen = Self.port(pen), pixel != pen else { return nil }
        if text.hasPrefix("[") && text.hasSuffix("]") && text.contains(":") {
            text = String(text.dropFirst().dropLast())
        }
        guard !text.contains("["), !text.contains("]") else { return nil }
        if text.contains(":") {
            let components = text.split(separator: "%", omittingEmptySubsequences: false)
            guard components.count <= 2, IPv6Address(String(components[0])) != nil,
                  components.count == 1 || NWEndpoint.Host(text).interface != nil else { return nil }
        } else {
            let host = text.hasSuffix(".") ? String(text.dropLast()) : text
            let labels = host.split(separator: ".", omittingEmptySubsequences: false)
            guard !host.isEmpty, labels.allSatisfy({ label in
                (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                    label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
            }) else { return nil }
            if labels.allSatisfy({ $0.allSatisfy(\.isNumber) }) {
                guard let ip = IPv4Address(text),
                      ip.rawValue.map(String.init).joined(separator: ".") == text else { return nil }
            }
        }
        self.address = text
        self.pixel = pixel
        self.pen = pen
    }

    static func port(_ value: String) -> UInt16? {
        guard value.allSatisfy({ $0.isASCII && $0.isNumber }), let port = UInt16(value), port > 0 else { return nil }
        return port
    }
}

#if os(iOS)
import SwiftUI

/// The same small wallpaper on both screens illustrates the first connection.
/// It is decorative and never represents a real desktop or a discovery result.
private struct DevicePairIllustration: View {
    @Environment(\.colorScheme) private var appearance
    private var edge: Color { appearance == .dark ? .gray : Color(white: 0.16) }

    private var wallpaper: some View {
        LinearGradient(colors: [Color(red: 0.14, green: 0.11, blue: 0.4),
                                Color(red: 0.41, green: 0.33, blue: 0.84),
                                Color(red: 0.78, green: 0.8, blue: 1)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay {
                GeometryReader { proxy in
                    let width = proxy.size.width, height = proxy.size.height
                    Path { p in
                        p.move(to: CGPoint(x: 0, y: height * 0.12))
                        p.addCurve(to: CGPoint(x: width, y: height * 0.21),
                                   control1: CGPoint(x: width * 0.34, y: height * 1.5),
                                   control2: CGPoint(x: width * 0.7, y: -height * 0.22))
                        p.addLine(to: CGPoint(x: width, y: height))
                        p.addLine(to: CGPoint(x: 0, y: height))
                        p.closeSubpath()
                    }.fill(.linearGradient(colors: [.white.opacity(0.52), .indigo.opacity(0.6), .cyan.opacity(0.9)],
                                           startPoint: .top, endPoint: .bottomTrailing))
                    Path { p in
                        p.move(to: CGPoint(x: 0, y: height * 0.8))
                        p.addCurve(to: CGPoint(x: width, y: height * 0.06),
                                   control1: CGPoint(x: width * 0.7, y: height * 0.33),
                                   control2: CGPoint(x: width * 0.76, y: height * 1.18))
                        p.addLine(to: CGPoint(x: width, y: height))
                        p.addLine(to: CGPoint(x: 0, y: height))
                        p.closeSubpath()
                    }.fill(.linearGradient(colors: [.blue.opacity(0.25), .indigo],
                                           startPoint: .topTrailing, endPoint: .bottomLeading))
                }
            }
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            VStack(spacing: 0) {
                wallpaper
                    .overlay {
                        Image(systemName: "cursorarrow")
                            .font(.title2.bold()).foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                    }
                    .frame(width: 140, height: 85)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .padding(4)
                    .background(edge, in: RoundedRectangle(cornerRadius: 10))
                Rectangle().fill(.linearGradient(colors: [.gray, .gray.opacity(0.4)], startPoint: .top, endPoint: .bottom))
                    .frame(width: 34, height: 13)
                Capsule().fill(.gray.opacity(0.65)).frame(width: 57, height: 3)
            }
            .padding(.trailing, 26)
            wallpaper.frame(width: 39, height: 79)
                .overlay(alignment: .top) { Capsule().frame(width: 14, height: 4).padding(.top, 3) }
                .foregroundStyle(.black)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .padding(3)
                .background(edge, in: RoundedRectangle(cornerRadius: 11))
                .shadow(color: .black.opacity(0.21), radius: 4, x: -2, y: 2)
                .offset(y: 3)
        }
        .shadow(color: .black.opacity(0.09), radius: 7, y: 5)
        .accessibilityHidden(true)
    }
}

struct HostWelcome: View {
    @Environment(\.verticalSizeClass) private var height
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        VStack(spacing: 8) {
            if height != .compact && !type.isAccessibilitySize {
                DevicePairIllustration().padding(.bottom, 15)
            }
            Text("Connect to your Mac").font(.title2.bold())
            Text("Start FastPort Host on your Mac to find it on this network.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 335)
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .listRowBackground(Color.clear)
    }
}

struct HostActionRow: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    let icon: String
    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: icon)
                .font(.title2.weight(.medium))
                .frame(width: 30)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline).foregroundStyle(.primary)
                Text(detail).foregroundStyle(.secondary).font(.subheadline)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.forward").font(.footnote.bold()).foregroundStyle(.tertiary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(minHeight: 50)
        .padding(.vertical, 2).contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct ManualHostForm: View {
    let select: (FluxHost) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var editing: Bool
    @State private var address = ""
    @State private var pixel = "9000"
    @State private var pen = "9001"
    @State private var showPorts = false

    private var endpoint: ManualHostAddress? {
        ManualHostAddress(address, pixel: pixel, pen: pen)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Host (IP or hostname)", text: $address)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.go)
                        .focused($editing)
                        .onSubmit(connect)
                        .privacySensitive()
                } header: {
                    Text("Host")
                } footer: {
                    if !address.isEmpty && ManualHostAddress(address, pixel: "9000", pen: "9001") == nil {
                        Text("Enter an IP address or hostname without a URL or port.")
                    } else {
                        Text("Use a trusted local network or VPN.")
                    }
                }
                Section {
                    DisclosureGroup("Advanced", isExpanded: $showPorts) {
                        field("Pixel port", value: $pixel)
                        field("Pen port", value: $pen)
                        Button("Restore default ports") { pixel = "9000"; pen = "9001" }
                            .disabled(pixel == "9000" && pen == "9001")
                    }
                } footer: {
                    if ManualHostAddress.port(pixel) == nil || ManualHostAddress.port(pen) == nil ||
                        ManualHostAddress.port(pixel) == ManualHostAddress.port(pen) {
                        Text("Use two different ports from 1 to 65535.")
                    }
                }
                Section {
                    Button(action: connect) {
                        Text("Connect").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(endpoint == nil)
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Connect by IP")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .onAppear { editing = true }
        }
    }

    private func field(_ title: LocalizedStringKey, value: Binding<String>) -> some View {
        LabeledContent(title) {
            TextField(title, text: value).multilineTextAlignment(.trailing)
                .keyboardType(.numberPad).monospacedDigit()
                .frame(minWidth: 68)
        }
    }

    private func connect() {
        guard let endpoint else { return }
        dismiss()
        select(FluxHost(id: "\(endpoint.address):\(endpoint.pixel)", name: endpoint.address,
                        pixelPort: endpoint.pixel, penPort: endpoint.pen, version: "manual", certSHA256: "",
                        endpoint: .hostPort(host: .init(endpoint.address), port: .init(integerLiteral: endpoint.pixel))))
    }
}

struct ViewerSettings: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("watch.controls") private var watchEnabled = false
    @AppStorage(ViewerPrivacy.key) private var protection = false
    @State private var search = ""
    @State private var practice = false
    @ObservedObject private var savedView = ViewReferenceStore.shared
    @ObservedObject private var narration = NarrationRecorder.shared

    private enum Row: CaseIterable {
        case protection, icons, takes, savedView, watch, gestures, guide, report, notes

        var keywords: String {
            switch self {
            case .protection: String(localized: "Viewer protection") + " Face ID Touch ID"
            case .icons: String(localized: "App icon")
            case .takes: String(localized: "Takes") + " " + String(localized: "Record narration")
            case .savedView: String(localized: "Delete saved view")
            case .watch: String(localized: "Allow Apple Watch controls")
            case .gestures: String(localized: "Practice gestures")
            case .report: String(localized: "Support report")
            case .guide: [String(localized: "Connection guide"), String(localized: "Pair Mac"),
                          String(localized: "Keyboard and clipboard"), String(localized: "Pointer"),
                          String(localized: "Controls"), String(localized: "Connect by IP")].joined(separator: " ")
            case .notes:
                // Search typed on a keyboard usually has the straight apostrophe.
                [String(localized: "What’s new"), String(localized: "What’s new").replacingOccurrences(of: "’", with: "'"),
                 String(localized: "Release notes")].joined(separator: " ")
            }
        }
    }

    private var rows: Set<Row> {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return Set(Row.allCases.filter {
            ($0 != .icons || UIApplication.shared.supportsAlternateIcons) &&
            ($0 != .takes || !narration.takes.isEmpty) &&
            ($0 != .savedView || savedView.current != nil) &&
            (term.isEmpty || $0.keywords.localizedStandardContains(term))
        })
    }

    var body: some View {
        NavigationStack {
            List {
                if rows.contains(.protection) || rows.contains(.icons) {
                    Section {
                        if rows.contains(.protection) {
                            ViewerProtectionButton()
                                .accessibilityValue(protection ? Text("On") : Text("Off"))
                        }
                        if rows.contains(.icons) {
                            NavigationLink {
                                AppIconPicker()
                            } label: {
                                Label("App icon", systemImage: "app.dashed")
                            }
                        }
                    }
                }
                if rows.contains(.takes) {
                    Section {
                        NavigationLink {
                            NarrationTakesView()
                        } label: {
                            Label("Takes", systemImage: "waveform")
                        }
                    }
                }
                if rows.contains(.savedView), let saved = savedView.current {
                    Section {
                        Button(role: .destructive) { savedView.delete() } label: {
                            Label("Delete saved view", systemImage: "trash")
                        }
                    } footer: {
                        Text("One picture of \(saved.name) from \(saved.saved.formatted(date: .omitted, time: .shortened)) is kept on this device. It is deleted after 8 hours.")
                    }
                }
                if rows.contains(.watch) {
                    Section {
                        Toggle(isOn: $watchEnabled) {
                            Label("Allow Apple Watch controls", systemImage: "applewatch")
                        }
                    } footer: {
                        Text("Use your Watch to change slides or open Mission Control when one session is active.")
                    }
                }
                if rows.contains(where: [.gestures, .guide, .report, .notes].contains) {
                    Section {
                        if rows.contains(.guide) {
                            NavigationLink {
                                ConnectionGuide()
                            } label: {
                                Label("Connection guide", systemImage: "book")
                            }
                        }
                        if rows.contains(.notes) {
                            NavigationLink {
                                ReleaseNotesView()
                            } label: {
                                Label("What’s new", systemImage: "sparkles")
                            }
                        }
                        if rows.contains(.gestures) {
                            Button { practice = true } label: {
                                Label("Practice gestures", systemImage: "hand.tap")
                            }
                        }
                        if rows.contains(.report) {
                            NavigationLink {
                                SupportReportView(record: FailureStore().last)
                            } label: {
                                Label("Support report", systemImage: "doc.text")
                            }
                        }
                    }
                }
            }
            .overlay {
                if rows.isEmpty { ContentUnavailableView.search(text: search) }
            }
            .onAppear { savedView.refresh() }
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always))
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .fullScreenCover(isPresented: $practice) { GesturePractice() }
        }
    }
}

private struct ConnectionGuide: View {
    var body: some View {
        List {
            Section("Connect to your Mac") {
                Text("Turn on Streaming in FastPort Host, then select your Mac. If it doesn’t appear, use Connect by IP.")
                Text("Use a trusted local network or VPN. The video connection doesn’t verify the Mac’s identity.")
            }
            Section("Pair Mac") {
                Text("Turn off Streaming before showing a code. Pair Mac adds audio, Mac commands and a temporary display. Start Streaming again after pairing.")
            }
            Section("Controls") {
                Text("While connected, open Controls to adjust the pointer, keyboard and clipboard. With the short toolbar, tap More (…) first. Tap the connection status for paired features.")
            }
        }
        .navigationTitle("Connection guide")
        .navigationBarTitleDisplayMode(.inline)
    }
}
#endif
