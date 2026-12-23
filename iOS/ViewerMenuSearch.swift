import SwiftUI

/// Asks the Mac to search the active app's menus. Results live only here and
/// only while the search is open. They can't be pinned.
@MainActor
final class ViewerMenuSearch: ObservableObject {
    typealias Message = MenuSearchMessage
    enum Phase: Equatable {
        case idle, searching, unavailable
        case results([Message.Item], truncated: Bool)
    }

    /// The owner turned the option on and the paired Mac said so.
    @Published private(set) var offered = false
    @Published private(set) var phase = Phase.idle
    @Published private(set) var note: String?
    @Published private(set) var running = false
    /// Waits for Run or Cancel.
    @Published var asking: Message.Item?
    /// A picture is on screen. A Mac can attach again before its first frame,
    /// and nobody may act on a Mac they can't see.
    @Published var live = false {
        didSet { if oldValue && !live { clear() } }
    }

    private var send: ((Message.Request) -> Bool)?
    private var shown: [String]?
    private var searchID: UUID?
    private var runID: UUID?
    private var waiting: Task<Void, Never>?
    private var asked = ContinuousClock.now
    private let patience: Duration
    /// The Mac forgets its results after 30 seconds.
    private let freshness: Duration

    init(patience: Duration = .seconds(4), freshness: Duration = .seconds(25)) {
        self.patience = patience
        self.freshness = freshness
    }

    func connect(_ send: @escaping (Message.Request) -> Bool) { self.send = send }

    /// Nil when the attachment to the Mac ended.
    func receive(_ payload: Data?) {
        guard let payload else {
            offered = false
            clear()
            return
        }
        guard let reply = try? JSONDecoder().decode(Message.Reply.self, from: payload) else { return }
        switch reply {
        case .offered(let on):
            offered = on
            if !on { clear() }
        case .results(let id, _, let items, let truncated):
            guard id == searchID else { return }
            searchID = nil
            phase = .results(Array(items.prefix(Message.maximumResults)), truncated: truncated)
        case .unavailable(let id):
            guard id == searchID else { return }
            searchID = nil
            phase = .unavailable
        case .ran(let id, let outcome):
            guard id == runID else { return }
            finish(outcome)
        }
    }

    func clear() {
        waiting?.cancel()
        searchID = nil
        runID = nil
        shown = nil
        running = false
        asking = nil
        phase = .idle
        note = nil
    }

    /// Run in a task that is cancelled by the next change to the text. The app
    /// is part of the key, so results for another app are never kept.
    func search(_ text: String, app: String, delay: Duration = .milliseconds(250)) async {
        guard offered, live, let query = Message.query(text) else { return clear() }
        guard shown != [app, query] || asked.duration(to: .now) > freshness else { return }
        if shown?.first != app { phase = .idle }
        note = nil
        do { try await Task.sleep(for: delay) } catch { return }
        guard offered, live else { return }
        begin(query, app: app)
    }

    private func begin(_ query: String, app: String) {
        let id = UUID()
        searchID = id
        shown = [app, query]
        asked = .now
        if case .results = phase {} else { phase = .searching }
        guard send?(.search(id: id, query: query)) == true else { return phase = .unavailable }
        wait { [weak self] in
            guard let self, self.searchID == id else { return }
            self.searchID = nil
            self.phase = .unavailable
        }
    }

    func run(_ item: Message.Item) {
        guard live, item.enabled, !running else { return }
        let id = UUID()
        guard send?(.run(id: id, token: item.token)) == true else { return finish(.unavailable) }
        runID = id
        running = true
        note = nil
        wait { [weak self] in
            guard let self, self.runID == id else { return }
            self.finish(.unconfirmed)
        }
    }

    private func finish(_ outcome: Message.Outcome) {
        runID = nil
        running = false
        switch outcome {
        case .done: note = String(localized: "The Mac ran the menu item.")
        case .stale: note = String(localized: "The menu changed. Search again.")
        case .unavailable: note = String(localized: "Menus aren’t available for this app right now.")
        case .unconfirmed: note = String(localized: "The Mac didn’t confirm that command. Check the picture.")
        }
        if let note { ViewerSpeech.announce(note) }
        // Each result works once. Look the menus up again for the next one.
        guard let shown, shown.count == 2, offered, live else { return }
        begin(shown[1], app: shown[0])
    }

    private func wait(_ expired: @escaping () -> Void) {
        waiting?.cancel()
        waiting = Task { [patience] in
            do { try await Task.sleep(for: patience) } catch { return }
            expired()
        }
    }
}

@MainActor
enum ViewerSpeech {
    static func announce(_ text: String) {
#if os(iOS)
        UIAccessibility.post(notification: .announcement, argument: text)
#endif
    }
}

#if os(iOS)
extension ViewerMenuSearch {
    func connect(_ companion: ViewerCompanion) {
        connect { [weak companion] in companion?.send($0, to: Message.feature, acting: $0.acts) == true }
        companion.onFeature(Message.feature) { [weak self] in self?.receive($0) }
    }
}

private struct MenuSearchKey: EnvironmentKey {
    static let defaultValue: ViewerMenuSearch? = nil
}

extension EnvironmentValues {
    var menuSearch: ViewerMenuSearch? {
        get { self[MenuSearchKey.self] }
        set { self[MenuSearchKey.self] = newValue }
    }
}

/// Goes below the fixed commands in the shortcuts list while a picture is live.
/// Shows nothing unless the paired Mac offers the search.
struct MenuSearchSection: View {
    let query: String
    let app: String
    let bundle: String
    @Environment(\.menuSearch) private var search

    static func covers(_ query: String, _ search: ViewerMenuSearch?) -> Bool {
        search?.offered == true && MenuSearchMessage.query(query) != nil
    }

    var body: some View {
        if let search { MenuSearchResults(search: search, query: query, app: app, bundle: bundle) }
    }
}

private struct MenuSearchResults: View {
    @ObservedObject var search: ViewerMenuSearch
    let query: String
    let app: String
    let bundle: String

    var body: some View {
        if MenuSearchSection.covers(query, search) {
            Section {
                if let note = search.note {
                    Label(note, systemImage: "info.circle").foregroundStyle(.secondary)
                }
                switch search.phase {
                case .idle, .searching:
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Searching menus…").foregroundStyle(.secondary)
                    }
                case .unavailable:
                    Text("Menus aren’t available for this app right now.").foregroundStyle(.secondary)
                case .results(let items, let truncated):
                    ForEach(items, id: \.token, content: row)
                    if items.isEmpty {
                        Text("No matching menu items.").foregroundStyle(.secondary)
                    }
                    if items.count == MenuSearchMessage.maximumResults {
                        Text("Showing the first 40 matches.").font(.footnote).foregroundStyle(.secondary)
                    }
                    if truncated {
                        Text("Some menus were not searched.").font(.footnote).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Menus in \(app)")
                    .task(id: [bundle, query, String(search.live)]) { await search.search(query, app: bundle) }
            }
        }
    }

    private func row(_ item: MenuSearchMessage.Item) -> some View {
        Button {
            if item.curated { search.run(item) } else { search.asking = item }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: item.path.last ?? "").foregroundStyle(item.enabled ? .primary : .secondary)
                Text(verbatim: item.path.joined(separator: " › ")).font(.subheadline).foregroundStyle(.secondary)
                if !item.enabled { Text("Unavailable").font(.caption).foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!item.enabled || search.running)
        .accessibilityLabel(Text(verbatim: item.path.last ?? ""))
        .accessibilityValue(Text(verbatim: item.path.dropLast().joined(separator: ", ")))
    }
}

/// Belongs outside the searched list. Asked from one of its rows, the question
/// closed on Run without running anything.
struct MenuRunQuestion: ViewModifier {
    @ObservedObject var search: ViewerMenuSearch
    let app: String

    func body(content: Content) -> some View {
        content.alert("Run \(search.asking?.path.joined(separator: " › ") ?? "") in \(app)?", isPresented: Binding(
            get: { search.asking != nil }, set: { if !$0 { search.asking = nil } }), presenting: search.asking) { item in
            Button("Run") { search.run(item) }
            Button("Cancel", role: .cancel) {}
        }
    }
}
#endif
