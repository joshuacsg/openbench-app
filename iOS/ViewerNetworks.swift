import SwiftUI

extension ViewerRoutes {
    static func live() -> ViewerRoutes {
        ViewerRoutes(store: .shared, actions: Actions(
            pairings: .saved,
            presence: { CompanionKey.presence(account: $0) },
            requireIdentity: { VerifiedHosts.shared.insert($0) },
            probe: { await RouteProbe.run($0, key: $1) }))
    }
}

extension PairedMac.Route {
    var label: String {
        switch kind {
        case .local: String(localized: "Local network")
        case .vpn: String(localized: "VPN")
        case .other: address
        }
    }
}

extension ViewerRoutes.Problem {
    var text: String {
        switch self {
        case .invalid: String(localized: "Enter an IP address, for example 100.90.1.4.")
        case .keyMissing: String(localized: "The pairing key is missing from this device. Pair this Mac again.")
        case .limit: String(localized: "A Mac can have up to four addresses. Remove one first.")
        case .otherMac: String(localized: "This address belongs to another Mac you paired. Forget that pairing first.")
        case .saving: String(localized: "Unlock your device to add this address.")
        case .unreachable(let address): String(localized: "\(address) didn’t respond.")
        case .mismatch(let address):
            String(localized: "A device at \(address) couldn’t prove it’s this Mac. It may be another Mac, or access was revoked.")
        }
    }
}

extension ViewerRoutes.Problem {
    /// The address the person tried, when the problem is about one.
    var address: String? {
        switch self {
        case .unreachable(let address), .mismatch(let address): address
        default: nil
        }
    }
}

/// The stream behind the sheet redraws it many times a second. Rebuilding an
/// open menu loses the tap on its item.
private struct RouteMenu: View, Equatable {
    let address: String
    let checking: Bool
    let use: () -> Void
    let remove: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.address == rhs.address && lhs.checking == rhs.checking }

    var body: some View {
        Menu {
            Button("Use this address", action: use).disabled(checking)
            Button("Remove address", role: .destructive, action: remove)
        } label: {
            Image(systemName: "ellipsis.circle").frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel("Actions for \(address)")
    }
}

/// The approved addresses, in the Mac companion sheet.
struct ViewerNetworks: View {
    @ObservedObject var routes: ViewerRoutes
    @Binding var check: Task<Void, Never>?
    @State private var adding = false
    @State private var input = ""

    var body: some View {
        if let current = routes.current {
            Section {
                if let mac = routes.mac {
                    ForEach(mac.routes) { route in
                        row(route, inUse: route.address == current)
                        // Next to the row that was tapped. The end of the
                        // section can be off screen.
                        if routes.checking == route.address { progress(route.address) }
                        else if let problem = routes.problem, problem.address == route.address { warning(problem) }
                    }
                } else {
                    LabeledContent(current) { Text("In use") }
                }
                if let address = routes.suggestion {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Also reach this Mac at \(address)?")
                        Button("Verify and add") { verify(address) }.disabled(routes.checking != nil)
                    }
                }
                if let address = routes.checking, !isListed(address) {
                    progress(address)
                } else if (routes.mac?.routes.count ?? 1) < PairedMac.maximumRoutes {
                    Button("Add address…") { input = ""; adding = true }.disabled(routes.checking != nil)
                }
                if let problem = routes.problem, !isListed(problem.address) { warning(problem) }
                if let mac = routes.mac {
                    Toggle("Switch automatically", isOn: Binding(get: { mac.automatic },
                                                                 set: { routes.setAutomatic($0) }))
                }
            } header: {
                Text("Networks")
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text("If the connection fails, FastPort can move to another address listed here. It first has to prove that it holds this pairing. TCP port 9003 must be reachable there.")
                    Text("Every device paired with this Mac shares one key, so this proves the pairing and nothing more.")
                }
            }
            .alert("Add address", isPresented: $adding) {
                TextField("IP address", text: $input)
                    .keyboardType(.numbersAndPunctuation)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Verify and add") { verify(input) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Enter this Mac’s address on another network, such as its VPN address.")
            }
        }
    }

    private func isListed(_ address: String?) -> Bool {
        routes.mac?.routes.contains { $0.address == address } ?? false
    }

    private func progress(_ address: String) -> some View {
        HStack { ProgressView(); Text("Checking \(address)…") }
    }

    private func warning(_ problem: ViewerRoutes.Problem) -> some View {
        Label(problem.text, systemImage: "exclamationmark.triangle")
            .font(.callout).foregroundStyle(.orange)
    }

    private func verify(_ address: String) {
        check?.cancel()
        check = Task { @MainActor in
            let before = routes.mac?.routes.count ?? 0
            await routes.approve(address)
            guard !Task.isCancelled else { return }
            if let problem = routes.problem { VoiceOver.say(problem.text) }
            else if let added = routes.mac, added.routes.count > before, let route = added.routes.last {
                VoiceOver.say(String(localized: "Verified \(route.address)"))
            }
        }
    }

    private func use(_ address: String) {
        check?.cancel()
        check = Task { @MainActor in
            await routes.use(address)
            guard !Task.isCancelled else { return }
            if let problem = routes.problem { VoiceOver.say(problem.text) }
        }
    }

    @ViewBuilder private func row(_ route: PairedMac.Route, inUse: Bool) -> some View {
        let details = VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: route.kind == .other ? route.address : "\(route.address) · \(route.label)")
                .monospacedDigit()
            Group {
                if inUse { Text("In use") }
                else { Text("Verified \(route.verified, format: .relative(presentation: .named))") }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        if inUse {
            details.accessibilityElement(children: .combine)
        } else {
            HStack {
                details.accessibilityElement(children: .combine)
                Spacer(minLength: 0)
                RouteMenu(address: route.address, checking: routes.checking != nil,
                          use: { use(route.address) }, remove: { routes.remove(route.address) })
                    .equatable()
            }
        }
    }
}

/// Why no address worked, in the retry card.
struct RouteReport: View {
    @ObservedObject var routes: ViewerRoutes
    let close: () -> Void

    var body: some View {
        if routes.choosing {
            Text("Checking this Mac’s addresses…").font(.callout).foregroundStyle(.secondary)
        } else if !problems.isEmpty {
            ViewThatFits(in: .vertical) {
                list
                ScrollView { list }
            }
        }
    }

    private var problems: [ViewerRoutes.Problem] {
        (routes.mac?.routes ?? []).compactMap { route in
            switch routes.results[route.address] {
            case .unreachable?: .unreachable(route.address)
            case .identityMismatch?: .mismatch(route.address)
            case .proved?, nil: nil
            }
        }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(problems, id: \.text) { problem in
                VStack(alignment: .leading, spacing: 4) {
                    Text(problem.text).font(.callout)
                    if case .mismatch(let address) = problem, routes.canRemove(address) {
                        Button("Remove address", role: .destructive) { routes.remove(address) }
                    }
                }
            }
            if routes.results.values.contains(.identityMismatch) {
                Button("Pair again") {
                    PairingRequest.pending = true
                    close()
                }
            }
        }
        .multilineTextAlignment(.leading)
        .buttonStyle(.borderless)
    }
}

/// Carries Pair again from a session that is closing to the host list.
@MainActor
enum PairingRequest {
    static var pending = false

    static func take() -> Bool {
        defer { pending = false }
        return pending
    }
}

/// Follows the session, and puts the controls back once a new route shows its
/// picture. Sound and the microphone stay off until the person starts them.
struct RouteUpdates: ViewModifier {
    @ObservedObject var routes: ViewerRoutes
    @ObservedObject var session: StreamSession
    let companion: ViewerCompanion
    @Binding var showKeys: Bool
    @Binding var showKeyboard: Bool
    @State private var keysBefore = false

    private struct Progress: Equatable {
        let verified: Bool
        let picture: Bool
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: Progress(verified: session.identity.phase == .verified,
                                   picture: session.videoReady)) { old, now in
                guard now.verified, let address = session.remoteHostIP else { return }
                if !old.verified { routes.verified(at: address) }
                if now.picture, let route = routes.arrived() { arrive(route) }
            }
            .onChange(of: showKeys) { _, shown in
                // An outage hides them. That is not the person's choice.
                if session.state == .connected { keysBefore = shown }
            }
            .onChange(of: routes.arriving) { _, route in if route != nil { showKeyboard = false } }
    }

    private func arrive(_ route: PairedMac.Route) {
        showKeys = keysBefore
        // After the text field that the Mac may report in this same update.
        Task { showKeyboard = false }
        companion.show(String(localized: "Reconnected through \(route.label)."))
    }
}
