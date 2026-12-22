import SwiftUI

// MARK: - Shortcuts

struct ShortcutStep: Codable, Hashable {
    var key: String
    var modifiers: UInt16

    init(_ key: String, _ modifiers: UInt16 = 8) {
        self.key = key
        self.modifiers = modifiers
    }

    // Wire values used by InputManager. Only these keys can be selected or replayed.
    static let keys = Array("abcdefghijklmnopqrstuvwxyz0123456789-=[]\\;',./`").map(String.init)
        + ["Space", "Enter", "Tab", "Escape", "Backspace", "Delete", "Home", "End",
           "PageUp", "PageDown", "ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown"]
        + (1...12).map { "F\($0)" }

    static let flags: [(mask: UInt16, symbol: String, name: String)] = [
        (2, "⌃", String(localized: "Control")), (4, "⌥", String(localized: "Option")),
        (1, "⇧", String(localized: "Shift")), (8, "⌘", String(localized: "Command"))
    ]

    /// The most steps one shortcut can hold.
    static let limit = 3

    var valid: Bool { (1...15).contains(modifiers) && Self.keys.contains(key) }

    static func label(_ key: String) -> String {
        switch key {
        case "Enter": String(localized: "Return")
        case "Backspace": String(localized: "Delete")
        case "Delete": String(localized: "Forward Delete")
        case "ArrowLeft": String(localized: "Left Arrow")
        case "ArrowRight": String(localized: "Right Arrow")
        case "ArrowUp": String(localized: "Up Arrow")
        case "ArrowDown": String(localized: "Down Arrow")
        case "PageUp": String(localized: "Page Up")
        case "PageDown": String(localized: "Page Down")
        case "Home": String(localized: "Home")
        case "End": String(localized: "End")
        case "Space": String(localized: "Space")
        case "Tab": String(localized: "Tab")
        case "Escape": String(localized: "Escape")
        default: key.uppercased()
        }
    }

    func description(spoken: Bool) -> String {
        let flags = Self.flags.filter { modifiers & $0.mask != 0 }
        if spoken { return (flags.map(\.name) + [Self.label(key)]).joined(separator: " ") }
        let symbols = ["Enter": "↩", "Tab": "⇥", "ArrowLeft": "←", "ArrowRight": "→",
                       "ArrowUp": "↑", "ArrowDown": "↓", "Backspace": "⌫", "Delete": "⌦"]
        return flags.map(\.symbol).joined() + (symbols[key] ?? Self.label(key))
    }
}

enum ViewerShortcut: Hashable, Codable {
    case keys(String, [ShortcutStep])
    case menu([String], bundle: String)

    var title: String {
        switch self {
        case .keys(let name, _): name
        case .menu(let path, _): path.last ?? ""
        }
    }

    func detail(spoken: Bool = false) -> String {
        switch self {
        case .keys(_, let steps):
            steps.map { $0.description(spoken: spoken) }.joined(separator: spoken ? ", " : "  →  ")
        case .menu(let path, _):
            path.dropLast().joined(separator: spoken ? ", " : " › ")
        }
    }

    func matches(_ query: String) -> Bool {
        let text = [title, detail(), detail(spoken: true)].joined(separator: " ")
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { text.localizedStandardContains(String($0)) }
    }

    var valid: Bool {
        switch self {
        case .keys(let name, let steps):
            return !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && name.count <= 60
                && (1...ShortcutStep.limit).contains(steps.count) && steps.allSatisfy(\.valid)
        case .menu(let path, let bundle):
            return !bundle.isEmpty && (2...3).contains(path.count) && path.allSatisfy {
                $0.utf8.count <= 64 && !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && $0.rangeOfCharacter(from: .controlCharacters) == nil
            }
        }
    }

    static func menuItems(_ paths: [[String]], bundle: String) -> [Self] {
        var seen = Set<[String]>()
        return paths.compactMap { path in
            let item = Self.menu(path, bundle: bundle)
            return item.valid && seen.insert(path).inserted ? item : nil
        }
    }

    func available(in menu: [Self]) -> Bool {
        guard valid else { return false }
        if case .menu = self { return menu.contains(self) }
        return true
    }
}

enum ShortcutPreset: String, CaseIterable, Codable {
    case general = ""
    case finder = "com.apple.finder"
    case safari = "com.apple.Safari"
    case chrome = "com.google.Chrome"
    case firefox = "org.mozilla.firefox"
    case mail = "com.apple.mail"
    case messages = "com.apple.MobileSMS"
    case notes = "com.apple.Notes"
    case preview = "com.apple.Preview"
    case terminal = "com.apple.Terminal"
    case xcode = "com.apple.dt.Xcode"
    case code = "com.microsoft.VSCode"
    case slack = "com.tinyspeck.slackmacgap"
    case word = "com.microsoft.Word"
    case excel = "com.microsoft.Excel"
    case keynote = "com.apple.iWork.Keynote"

    var name: String {
        switch self {
        case .general: String(localized: "Mac essentials")
        case .finder: "Finder"
        case .safari: "Safari"
        case .chrome: "Google Chrome"
        case .firefox: "Firefox"
        case .mail: String(localized: "Mail")
        case .messages: String(localized: "Messages")
        case .notes: String(localized: "Notes")
        case .preview: String(localized: "Preview")
        case .terminal: String(localized: "Terminal")
        case .xcode: "Xcode"
        case .code: "Visual Studio Code"
        case .slack: "Slack"
        case .word: "Microsoft Word"
        case .excel: "Microsoft Excel"
        case .keynote: "Keynote"
        }
    }

    static func selected(bundle: String, manual: Self) -> Self {
        guard !bundle.isEmpty else { return manual }
        switch bundle.lowercased() {
        case "com.apple.ichat": return .messages
        case "com.microsoft.edgemac", "com.brave.browser", "com.google.chrome.canary": return .chrome
        case "com.apple.safaritechnologypreview": return .safari
        case "com.googlecode.iterm2": return .terminal
        case "com.microsoft.vscodeinsiders", "com.todesktop.230313mzl4w4u92": return .code
        default: return allCases.first { $0.rawValue.lowercased() == bundle.lowercased() } ?? .general
        }
    }

    var suggestions: [ViewerShortcut] {
        func key(_ title: LocalizedStringResource, _ key: String, _ mask: UInt16 = 8) -> ViewerShortcut {
            .keys(String(localized: title), [ShortcutStep(key, mask)])
        }
        let newTab = key("New Tab", "t")
        let newWindow = key("New Window", "n")
        let nextTab = key("Next Tab", "Tab", 2)
        let formatting = [key("Bold", "b"), key("Italic", "i"), key("Underline", "u")]
        switch self {
        case .general: return []
        case .finder:
            return [key("Go to Folder", "g", 9), key("New Folder", "n", 9), key("Get Info", "i"),
                    newWindow, newTab, key("Show Hidden Files", ".", 9)]
        case .safari, .chrome, .firefox:
            return [key("Address Bar", "l"), newTab, key("Reload", "r"), key("Reopen Tab", "t", 9),
                    nextTab, key("Back", "["), key("Forward", "]"), key("Bookmark", "d")]
        case .mail:
            return [key("New Message", "n"), key("Reply", "r"), key("Forward message", "f", 9),
                    key("Reply All", "r", 9), key("Get Mail", "n", 9)]
        case .messages: return [key("New Message", "n"), key("Details", "i"), key("Find", "f")]
        case .notes: return [key("New Note", "n"), key("Checklist", "l", 9)] + formatting
        case .preview:
            return [key("Zoom In", "="), key("Zoom Out", "-"), key("Actual Size", "0"), key("Rotate Left", "l")]
        case .terminal: return [newTab, newWindow, key("Clear Screen", "k"), key("Find", "f")]
        case .xcode:
            return [key("Build", "b"), key("Run", "r"), key("Open Quickly", "o", 9),
                    key("Test", "u"), key("Find in Workspace", "f", 9), key("Toggle Breakpoint", "\\")]
        case .code:
            return [key("Command Palette", "p", 9), key("Quick Open", "p"), key("Sidebar", "b"),
                    key("Terminal", "`", 2), key("Search Files", "f", 9), key("Toggle Comment", "/")]
        case .slack: return [key("Jump to Conversation", "k"), key("Search", "g"), key("New Message", "n")]
        case .word: return formatting + [key("New Document", "n"), key("Insert Link", "k")]
        case .excel: return [key("Format Cells", "1"), key("New Workbook", "n"), key("Bold", "b")]
        case .keynote: return [key("Play", "p", 12), key("New Slide", "n", 9), key("Duplicate", "d")]
        }
    }

    static let essentials: [ViewerShortcut] =
        [.keys(String(localized: "Copy"), [.init("c")]), .keys(String(localized: "Paste"), [.init("v")]),
         .keys(String(localized: "Undo"), [.init("z")]), .keys(String(localized: "Redo"), [.init("z", 9)]),
         .keys(String(localized: "Select All"), [.init("a")]), .keys(String(localized: "Find"), [.init("f")]),
         .keys(String(localized: "Save"), [.init("s")]), .keys(String(localized: "Open"), [.init("o")]),
         .keys(String(localized: "Full Screen"), [.init("f", 10)]),
         .keys(String(localized: "Spotlight"), [.init("Space")])]
}

// MARK: - Recording

/// Collects chords for the editor under the same rule as its pickers.
struct ShortcutRecorder: Equatable {
    enum Result: Equatable { case stored(ShortcutStep), modifier, needsModifier, unsupported, ignored }

    private static let modifierKeys: [String: UInt16] = ["Shift": 1, "Control": 2, "Alt": 4, "Meta": 8]
    private let original: [ShortcutStep]
    private(set) var steps: [ShortcutStep] = []
    /// Modifiers held without a key yet. Shown, never stored.
    private(set) var pending: UInt16 = 0
    private var held = Set<String>()

    init(replacing original: [ShortcutStep]) { self.original = original }

    var full: Bool { steps.count >= ShortcutStep.limit }
    /// Recording nothing changes nothing.
    var result: [ShortcutStep] { steps.isEmpty ? original : steps }

    mutating func press(_ name: String, modifiers: UInt16) -> Result {
        if let mask = Self.modifierKeys[name] {
            pending = (modifiers | mask) & 15
            return .modifier
        }
        // The live keyboard path calls the space bar " ".
        let key = name == " " ? "Space" : (name.utf8.count == 1 ? name.lowercased() : name)
        guard held.insert(key).inserted, !full else { return .ignored }
        guard ShortcutStep.keys.contains(key) else { return .unsupported }
        let step = ShortcutStep(key, modifiers & 15)
        guard step.valid else { return .needsModifier }
        steps.append(step)
        return .stored(step)
    }

    mutating func release(_ name: String) {
        if let mask = Self.modifierKeys[name] {
            pending &= ~mask
            // The system can swallow a key-up while Command is held.
            held.removeAll()
        } else {
            held.remove(name == " " ? "Space" : (name.utf8.count == 1 ? name.lowercased() : name))
        }
    }
}

/// One recording in the editor. Hardware keys and the on-screen Mac keys both
/// end here. `keys` is a private input manager that never has a route to the
/// Mac, so nothing pressed while recording can be sent.
@MainActor
final class ShortcutRecording: ObservableObject {
    @Published private(set) var recorder: ShortcutRecorder?
    @Published private(set) var last: ShortcutRecorder.Result?
    let keys = InputManager()
    var onResult: ((ShortcutRecorder.Result) -> Void)?
    private var finish: (([ShortcutStep]) -> Void)?

    func start(replacing steps: [ShortcutStep], finish: @escaping ([ShortcutStep]) -> Void) {
        recorder = ShortcutRecorder(replacing: steps)
        last = nil
        self.finish = finish
        keys.sendControl = { [weak self] message in
            switch message {
            case .keyEvent(let key, let modifiers, let pressed):
                if pressed { self?.press(key, modifiers: modifiers) } else { self?.release(key) }
            case .textInput(let text):
                // The on-screen keys type plain and shifted letters as text.
                self?.press(text, modifiers: text != text.lowercased() ? 1 : 0)
                self?.release(text)
            default: break
            }
        }
    }

    func press(_ name: String, modifiers: UInt16) {
        guard let result = recorder?.press(name, modifiers: modifiers), result != .ignored else { return }
        last = result
        onResult?(result)
        if recorder?.full == true { stop() }
    }

    func release(_ name: String) { recorder?.release(name) }

    /// Keep what is shown.
    func stop() {
        guard let steps = recorder?.result else { return }
        let finish = finish
        cancel()
        finish?(steps)
    }

    /// Keep the steps from before.
    func cancel() {
        keys.sendControl = nil
        finish = nil
        if recorder != nil { recorder = nil }
    }
}

// One record per machine. The empty scope is machine-wide. Manual presets use
// their canonical bundle so app pins also work when that Mac becomes paired.
struct ShortcutLibrary: Codable, Equatable {
    var manual = ShortcutPreset.general
    private var pins: [String: [ViewerShortcut]] = [:]

    static func storageKey(_ hostKey: String) -> String { "viewer.shortcuts.v1." + hostKey }

    init() {}

    init(data: Data) {
        self = (try? JSONDecoder().decode(Self.self, from: data)) ?? Self()
    }

    func favorites(_ scope: String) -> [ViewerShortcut] {
        (pins[scope] ?? []).filter { item in
            guard item.valid else { return false }
            if case .menu(_, let bundle) = item { return scope == bundle }
            return true
        }
    }

    mutating func save(_ item: ViewerShortcut, in scope: String, replacing old: ViewerShortcut? = nil) {
        guard item.valid else { return }
        if case .menu(_, let bundle) = item, bundle != scope { return }
        var items = favorites(scope)
        guard !items.contains(item) else { return }
        if let old {
            guard let index = items.firstIndex(of: old) else { return }
            items[index] = item
        } else {
            items.append(item)
        }
        pins[scope] = items
    }

    mutating func remove(_ item: ViewerShortcut, from scope: String) {
        pins[scope] = favorites(scope).filter { $0 != item }
    }

    mutating func move(_ offsets: IndexSet, to destination: Int, in scope: String) {
        var items = favorites(scope)
        guard (0...items.count).contains(destination), offsets.allSatisfy(items.indices.contains) else { return }
        items.move(fromOffsets: offsets, toOffset: destination)
        pins[scope] = items
    }
}

struct ShortcutContext {
    let preset: ShortcutPreset
    let scope: String
    let menu: [ViewerShortcut]
    let suggestions: [ViewerShortcut]

    init(bundle: String, manual: ShortcutPreset, paths: [[String]]) {
        preset = .selected(bundle: bundle, manual: manual)
        scope = bundle.isEmpty ? manual.rawValue : bundle
        menu = ViewerShortcut.menuItems(paths, bundle: bundle)
        let specific = preset.suggestions
        suggestions = specific + ShortcutPreset.essentials.filter { !specific.contains($0) }
    }

    func inline(_ library: ShortcutLibrary) -> [(item: ViewerShortcut, scope: String?)] {
        var result: [(item: ViewerShortcut, scope: String?)] = []
        var seen = Set<ViewerShortcut>()
        func append(_ items: [ViewerShortcut], scope: String?) {
            for item in items where result.count < 3 && item.available(in: menu) && seen.insert(item).inserted {
                result.append((item, scope))
            }
        }
        if !scope.isEmpty { append(library.favorites(scope), scope: scope) }
        append(library.favorites(""), scope: "")
        append(suggestions, scope: nil)
        return result
    }
}

@MainActor
final class ShortcutRunner {
    private var pending: Task<Void, Never>?

    func cancel() {
        pending?.cancel()
        pending = nil
    }

    func run(_ item: ViewerShortcut, connected: Bool, menu: [ViewerShortcut],
             input: InputManager, runMenu: ([String], String) -> Void) {
        cancel()
        guard connected, item.available(in: menu) else { return }
        switch item {
        case .menu(let path, let bundle):
            runMenu(path, bundle)
        case .keys(_, let steps):
            // Never suspend between down and up. InputManager owns release retries.
            func tap(_ step: ShortcutStep) {
                input.keyDown(step.key, modifiers: step.modifiers)
                input.keyUp(step.key, modifiers: step.modifiers)
            }
            tap(steps[0])
            guard steps.count > 1 else { return }
            pending = Task { @MainActor in
                for step in steps.dropFirst() {
                    do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
                    guard !Task.isCancelled else { return }
                    tap(step)
                }
            }
        }
    }
}

// Neither a title update nor a new menu listing changes the presentation or
// triggers another menu request. Coalesce simultaneous route and sheet changes.
struct ShortcutSession: Equatable {
    var host: String
    var bundle: String
    var scope: String
    var input: ObjectIdentifier
    var connected: Bool
    var presented: Bool

    func needsRefresh(after old: Self) -> Bool {
        guard connected else { return false }
        if bundle != old.bundle { return true }
        return presented && (!old.presented || !old.connected || host != old.host || input != old.input)
    }
}

#if os(iOS)
// MARK: - Viewer toolbar

struct ViewerCommandBar: View {
    private let hostKey: String
    private let bundleID: String
    private let appName: String
    private let menuPaths: [[String]]
    private let connected: Bool
    private let input: InputManager
    @Binding private var isPresented: Bool
    private let refresh: () -> Void
    private let runMenu: ([String], String) -> Void

    @AppStorage private var stored: Data
    @State private var runner = ShortcutRunner()
    @Environment(\.scenePhase) private var phase

    init(hostKey: String, bundleID: String, appName: String, menuPaths: [[String]],
         connected: Bool, input: InputManager, isPresented: Binding<Bool>,
         refresh: @escaping () -> Void, runMenu: @escaping ([String], String) -> Void) {
        self.hostKey = hostKey
        self.bundleID = bundleID
        self.appName = appName
        self.menuPaths = menuPaths
        self.connected = connected
        self.input = input
        _isPresented = isPresented
        self.refresh = refresh
        self.runMenu = runMenu
        _stored = AppStorage(wrappedValue: Data(), ShortcutLibrary.storageKey(hostKey))
    }

    private var library: ShortcutLibrary {
        get { ShortcutLibrary(data: stored) }
        nonmutating set {
            if let data = try? JSONEncoder().encode(newValue) { stored = data }
        }
    }

    var body: some View {
        let context = ShortcutContext(bundle: bundleID, manual: library.manual, paths: menuPaths)
        let session = ShortcutSession(host: hostKey, bundle: bundleID, scope: context.scope,
                                      input: ObjectIdentifier(input), connected: connected, presented: isPresented)
        CommandPalette(
            host: hostKey, context: context, automatic: !bundleID.isEmpty,
            app: appName.isEmpty ? (context.preset == .general ? bundleID : context.preset.name) : appName,
            connected: connected, library: Binding(get: { library }, set: { library = $0 }),
            isPresented: $isPresented, refresh: refresh
        ) { item in
            runner.run(item, connected: connected, menu: context.menu, input: input, runMenu: runMenu)
        }
        // Presentation belongs to the stable bar, independent of the live menu and title.
        .onAppear {
            if isPresented && connected { refresh() }
        }
        .onChange(of: session) { old, new in
            runner.cancel()
            if new.needsRefresh(after: old) { refresh() }
        }
        .onChange(of: appName) { if bundleID.isEmpty { runner.cancel() } }
        .onChange(of: phase) { if phase != .active { runner.cancel() } }
        .onDisappear { runner.cancel() }
    }
}

private struct CommandPalette: View {
    let host: String
    let context: ShortcutContext
    let automatic: Bool
    let app: String
    let connected: Bool
    @Binding var library: ShortcutLibrary
    @Binding var isPresented: Bool
    let refresh: () -> Void
    let run: (ViewerShortcut) -> Void

    @State private var query = ""
    @State private var draft: ShortcutDraft?
    @State private var inlineDraft: ShortcutDraft?
    @State private var editMode = EditMode.inactive

    private var appTitle: String { automatic ? app : context.preset.name }
    private var scopes: [String] { context.scope.isEmpty ? [""] : [context.scope, ""] }

    var body: some View {
        HStack(spacing: 5) {
            Button { isPresented = true } label: {
                Image(systemName: "command.square.fill")
                    .font(.title3)
                    .frame(width: 40, height: 36)
                    .background(.ultraThinMaterial, in: Capsule())
            }
            .accessibilityLabel("Shortcuts and Mac menus")
            ForEach(context.inline(library), id: \.item) { entry in
                let item = entry.item
                Button { run(item) } label: {
                    Text(verbatim: item.title)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .frame(minWidth: 44, maxWidth: 110, minHeight: 36, maxHeight: 36)
                        .background(.ultraThinMaterial, in: Capsule())
                }
                .disabled(!connected)
                .accessibilityLabel(Text(verbatim: item.title))
                .accessibilityValue(Text(verbatim: item.detail(spoken: true)))
                .contextMenu { actions(item, scope: entry.scope) }
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .fixedSize()
        .sheet(isPresented: $isPresented, onDismiss: reset) { palette }
        .sheet(item: $inlineDraft, content: editor)
        .onChange(of: host) { reset() }
        .onChange(of: context.scope) {
            draft = nil
            inlineDraft = nil
            editMode = .inactive
        }
    }

    private func reset() {
        query = ""
        editMode = .inactive
        draft = nil
        inlineDraft = nil
    }

    private var palette: some View {
        NavigationStack {
            List {
                if !connected {
                    Label("Disconnected", systemImage: "wifi.slash").foregroundStyle(.secondary)
                }
                if !automatic {
                    Picker("App preset", selection: $library.manual) {
                        ForEach(ShortcutPreset.allCases, id: \.self) { preset in
                            Text(verbatim: preset.name).tag(preset)
                        }
                    }
                }
                ForEach(scopes, id: \.self) { scope in favorites(scope) }
                if !editMode.isEditing {
                    results
                }
            }
            .navigationTitle("Shortcuts")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Search shortcuts and menus")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { isPresented = false }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    if editMode.isEditing || scopes.contains(where: { library.favorites($0).count > 1 }) {
                        Button {
                            withAnimation { editMode = editMode.isEditing ? .inactive : .active }
                        } label: {
                            if editMode.isEditing { Label("Finish reordering", systemImage: "checkmark") }
                            else { Label("Reorder favorites", systemImage: "arrow.up.arrow.down") }
                        }
                        .disabled(!query.isEmpty && !editMode.isEditing)
                    }
                    Button { draft = ShortcutDraft(scope: context.scope) } label: {
                        Label("New shortcut", systemImage: "plus")
                    }
                }
            }
            .environment(\.editMode, $editMode)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .sheet(item: $draft, content: editor)
        .onChange(of: query) { if !query.isEmpty { editMode = .inactive } }
    }

    private func editor(_ value: ShortcutDraft) -> some View {
        ShortcutEditor(initial: value, app: appTitle, appScope: context.scope, library: $library)
    }

    @ViewBuilder private var results: some View {
        let pinned = Set(scopes.flatMap { library.favorites($0) })
        let keys = context.suggestions.filter { !pinned.contains($0) && $0.matches(query) }
        let menu = context.menu.filter { !pinned.contains($0) && $0.matches(query) }
        if !keys.isEmpty {
            Section {
                ForEach(keys, id: \.self) { row($0, scope: nil) }
            } header: {
                if context.scope.isEmpty { Text("Mac essentials") }
                else { Text("Suggested for \(appTitle)") }
            }
        }
        if automatic {
            Section {
                ForEach(menu, id: \.self) { row($0, scope: nil) }
                if context.menu.isEmpty {
                    Text("No menu commands available.").foregroundStyle(.secondary)
                }
            } header: {
                HStack {
                    Text("Mac menus for \(appTitle)")
                    Spacer()
                    Button(action: refresh) {
                        Label("Refresh menus", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                    }
                    .disabled(!connected)
                }
            }
        }
        if !query.isEmpty && keys.isEmpty && menu.isEmpty && !pinned.contains(where: { $0.matches(query) }) {
            ContentUnavailableView.search(text: query)
        }
    }

    @ViewBuilder private func favorites(_ scope: String) -> some View {
        let items = library.favorites(scope).filter { editMode.isEditing || $0.matches(query) }
        if !items.isEmpty {
            Section {
                ForEach(items, id: \.self) { row($0, scope: scope) }
                    .onMove { offsets, destination in
                        library.move(offsets, to: destination, in: scope)
                    }
                    .moveDisabled(!query.isEmpty)
            } header: {
                if scope.isEmpty { Text("This Mac") }
                else { Text("Pinned for \(appTitle)") }
            }
        }
    }

    private func row(_ item: ViewerShortcut, scope: String?) -> some View {
        let available = item.available(in: context.menu)
        return HStack {
            Button { run(item) } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: item.title).foregroundStyle(.primary)
                    Text(verbatim: item.detail()).font(.subheadline).foregroundStyle(.secondary)
                    if !available { Text("Unavailable").font(.caption).foregroundStyle(.secondary) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!connected || !available || editMode.isEditing)
            .accessibilityLabel(Text(verbatim: item.title))
            .accessibilityValue(Text(verbatim: item.detail(spoken: true)))
            if !editMode.isEditing {
                Menu { actions(item, scope: scope) } label: {
                    Image(systemName: scope == nil ? "ellipsis.circle" : "pin.fill")
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Options for \(item.title)")
            }
        }
        .contextMenu { actions(item, scope: scope) }
    }

    @ViewBuilder private func actions(_ item: ViewerShortcut, scope: String?) -> some View {
        if case .keys(let title, let steps) = item {
            Button {
                let value = ShortcutDraft(scope: scope ?? context.scope, original: scope == nil ? nil : item,
                                          name: title, steps: steps)
                if isPresented { draft = value } else { inlineDraft = value }
            } label: {
                if scope == nil { Label("Customize", systemImage: "slider.horizontal.3") }
                else { Label("Edit", systemImage: "pencil") }
            }
        }
        ForEach(scopes, id: \.self) { target in
            if !library.favorites(target).contains(item) && (!target.isEmpty || isKey(item)) {
                Button { library.save(item, in: target) } label: {
                    if target.isEmpty { Label("Pin for this Mac", systemImage: "pin") }
                    else { Label("Pin for \(appTitle)", systemImage: "pin") }
                }
            }
        }
        if let scope {
            let items = library.favorites(scope)
            if let index = items.firstIndex(of: item) {
                if index > 0 {
                    Button { library.move(IndexSet(integer: index), to: index - 1, in: scope) } label: {
                        Label("Move Up", systemImage: "arrow.up")
                    }
                }
                if index + 1 < items.count {
                    Button { library.move(IndexSet(integer: index), to: index + 2, in: scope) } label: {
                        Label("Move Down", systemImage: "arrow.down")
                    }
                }
                Button(role: .destructive) {
                    library.remove(item, from: scope)
                } label: { Label("Remove Favorite", systemImage: "pin.slash") }
            }
        }
    }

    private func isKey(_ item: ViewerShortcut) -> Bool {
        if case .keys = item { return true }
        return false
    }
}

// MARK: - Shortcut editor

private struct ShortcutDraft: Identifiable {
    let id = UUID()
    var scope: String
    var original: ViewerShortcut?
    var name = ""
    var steps = [ShortcutStep("c")]

    var item: ViewerShortcut { .keys(name.trimmingCharacters(in: .whitespacesAndNewlines), steps) }
}

private struct ShortcutEditor: View {
    @State private var draft: ShortcutDraft
    let app: String
    let appScope: String
    @Binding var library: ShortcutLibrary
    @StateObject private var recording = ShortcutRecording()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase

    init(initial: ShortcutDraft, app: String, appScope: String, library: Binding<ShortcutLibrary>) {
        _draft = State(initialValue: initial)
        self.app = app
        self.appScope = appScope
        _library = library
    }

    var body: some View {
        let duplicate = library.favorites(draft.scope).contains(draft.item) && draft.item != draft.original
        NavigationStack {
            Form {
                Section {
                    TextField("Shortcut name", text: $draft.name)
                    if !appScope.isEmpty && draft.original == nil {
                        Picker("Pin for", selection: $draft.scope) {
                            Text(verbatim: app).tag(appScope)
                            Text("This Mac").tag("")
                        }
                    }
                    Text(verbatim: draft.item.detail())
                        .font(.headline)
                        .accessibilityLabel(Text(verbatim: draft.item.detail(spoken: true)))
                } footer: {
                    if duplicate { Text("Already pinned here.") }
                    else if draft.name.count > 60 { Text("Use up to 60 characters.") }
                    else { Text("Choose a key and at least one modifier for each step.") }
                }
                recorder
                if recording.recorder == nil {
                    ForEach(Array(draft.steps.enumerated()), id: \.offset) { index, step in
                        Section("Step \(index + 1)") {
                            Picker("Key", selection: Binding(get: { step.key }, set: { draft.steps[index].key = $0 })) {
                                ForEach(ShortcutStep.keys, id: \.self) { key in
                                    Text(verbatim: ShortcutStep.label(key)).tag(key)
                                }
                            }
                            .pickerStyle(.navigationLink)
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 56))]) {
                                ForEach(ShortcutStep.flags, id: \.mask) { flag in
                                    let selected = step.modifiers & flag.mask != 0
                                    Button { draft.steps[index].modifiers ^= flag.mask } label: {
                                        Text(verbatim: flag.symbol)
                                            .font(.title2)
                                            .frame(maxWidth: .infinity, minHeight: 44)
                                            .background(selected ? Color.accentColor : Color.secondary.opacity(0.12),
                                                        in: RoundedRectangle(cornerRadius: 10))
                                            .foregroundStyle(selected ? Color.white : Color.primary)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(Text(verbatim: flag.name))
                                    .accessibilityAddTraits(selected ? .isSelected : [])
                                }
                            }
                            if step.modifiers == 0 {
                                Text("Select a modifier.").font(.footnote).foregroundStyle(.secondary)
                            }
                            if draft.steps.count > 1 {
                                Button(role: .destructive) { draft.steps.remove(at: index) } label: {
                                    Label("Remove Step", systemImage: "minus.circle")
                                }
                            }
                        }
                    }
                    if draft.steps.count < ShortcutStep.limit {
                        Button { draft.steps.append(ShortcutStep("c")) } label: {
                            Label("Add Step", systemImage: "plus.circle")
                        }
                    }
                }
            }
            .onChange(of: phase) { if phase != .active { recording.stop() } }
            .onDisappear { recording.cancel() }
            .navigationTitle(draft.original == nil ? Text("New Shortcut") : Text("Edit Shortcut"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        library.save(draft.item, in: draft.scope, replacing: draft.original)
                        dismiss()
                    }
                    .disabled(!draft.item.valid || duplicate || recording.recorder != nil)
                }
            }
        }
    }

    @ViewBuilder private var recorder: some View {
        if let recorder = recording.recorder {
            Section {
                Text(verbatim: recorded(recorder, spoken: false))
                    .font(.title3.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 32)
                    .background { ShortcutCapture(recording: recording) }
                    .accessibilityLabel(Text(verbatim: recorded(recorder, spoken: true)))
                if recording.last == .needsModifier {
                    Text("Hold Command, Option, Control or Shift with a key.").font(.footnote)
                } else if recording.last == .unsupported {
                    Text("That key can’t be saved.").font(.footnote)
                }
                MacKeyDeck(input: recording.keys, clicks: false).frame(height: 236)
                    .padding(6)
                    .background(Color(white: 0.09), in: RoundedRectangle(cornerRadius: 12))
                    .foregroundStyle(.white)
                    .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
                HStack {
                    Button("Cancel", role: .cancel) { recording.cancel() }
                    Spacer()
                    Button("Stop") { recording.stop() }.disabled(recorder.steps.isEmpty)
                }
                .buttonStyle(.borderless)
            } header: {
                Text("Press up to 3 shortcuts")
            } footer: {
                Text("Use a connected keyboard or the keys here. Nothing goes to the Mac while recording.")
            }
        } else {
            Section {
                Button {
                    recording.onResult = announce
                    recording.start(replacing: draft.steps) { draft.steps = $0 }
                } label: { Label("Record shortcuts", systemImage: "record.circle") }
            } footer: {
                Text("Steps play one after another. Your pauses aren’t recorded. Some system shortcuts can’t be recorded. Choose their keys below.")
            }
        }
    }

    private func recorded(_ recorder: ShortcutRecorder, spoken: Bool) -> String {
        let held = ShortcutStep.flags.filter { recorder.pending & $0.mask != 0 }
        let pending = held.map { spoken ? $0.name : $0.symbol }.joined(separator: spoken ? " " : "")
        let parts = recorder.steps.map { $0.description(spoken: spoken) } + (pending.isEmpty ? [] : [pending])
        return parts.isEmpty ? "–" : parts.joined(separator: spoken ? ", " : "  →  ")
    }

    private func announce(_ result: ShortcutRecorder.Result) {
        let text: String
        switch result {
        case .stored(let step): text = step.description(spoken: true)
        case .needsModifier: text = String(localized: "Hold Command, Option, Control or Shift with a key.")
        case .unsupported: text = String(localized: "That key can’t be saved.")
        case .modifier, .ignored: return
        }
        UIAccessibility.post(notification: .announcement, argument: text)
    }
}

/// Holds the keyboard only while a recording is on screen.
private struct ShortcutCapture: UIViewRepresentable {
    let recording: ShortcutRecording

    func makeUIView(context: Context) -> ShortcutCaptureView {
        let view = ShortcutCaptureView()
        view.recording = recording
        return view
    }

    func updateUIView(_ view: ShortcutCaptureView, context: Context) { view.recording = recording }

    static func dismantleUIView(_ view: ShortcutCaptureView, coordinator: ()) { view.resignFirstResponder() }
}

final class ShortcutCaptureView: UIView {
    weak var recording: ShortcutRecording?

    override var canBecomeFirstResponder: Bool { true }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { becomeFirstResponder() }
    }

    // Consume every press. The recording is the only receiver.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for key in presses.compactMap(\.key) {
            recording?.press(InputCaptureView.uiKeyToName(key) ?? "",
                             modifiers: InputCaptureView.modifierBits(key.modifierFlags))
        }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for key in presses.compactMap(\.key) { recording?.release(InputCaptureView.uiKeyToName(key) ?? "") }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        pressesEnded(presses, with: event)
    }
}
#endif
