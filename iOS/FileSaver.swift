// Saves staged files into the folder the Mac's owner chose, one at a time, and
// reports only what the Mac confirmed.
import Combine
import Foundation

@MainActor
final class FileSaver: ObservableObject {
    static let feature = "file-save"

    struct Entry: Codable, Equatable, Identifiable {
        enum State: Codable, Equatable {
            case waiting, sending(percent: Int), saved(name: String), failed(FileSaveFailure), unknown, checking
        }
        /// The transfer's ID. A retry gets a new one, because the Mac remembers this one's result.
        var id = UUID()
        /// The staged item it came from. Meaningless after a relaunch.
        let item: UUID
        let mac: String
        let name: String
        let size: Int64
        var sha256 = Data()
        var date = Date()
        var state = State.waiting
        /// Dismissed while unknown. Kept so the same contents are checked before they are sent again.
        var hidden = false
    }

    private struct Active {
        let id: UUID
        let data: Data
        var window: FileSendWindow
        /// After this the Mac may commit at any moment, so silence means unknown.
        var finishing = false
    }

    @Published private(set) var entries: [Entry] = []
    @Published private(set) var folder: String?
    @Published private(set) var usable = false

    var send: ((FileSaveRequest) -> Bool)?
    var announce: ((String) -> Void)?

    private static let recordsKey = "viewer.unknownSaves.v1"
    private let defaults: UserDefaults
    private let patience: Duration
    private var mac = ""
    private var contents: [UUID: Data] = [:]
    private var active: Active?
    private var hashing: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    /// Checks that continue with a new transfer when the Mac says the first never arrived.
    private var resend: Set<UUID> = []

    init(defaults: UserDefaults = .standard, patience: Duration = .seconds(30)) {
        self.defaults = defaults
        self.patience = patience
    }

    var busy: Bool {
        entries.contains {
            switch $0.state {
            case .waiting, .sending, .checking: return true
            case .saved, .failed, .unknown: return false
            }
        }
    }

    var visible: [Entry] { entries.filter { !$0.hidden } }

    /// Unknown results from earlier sessions with the same Mac, for up to a week.
    func open(mac: String) {
        guard mac != self.mac else { return }
        self.mac = mac
        contents = [:]
        entries = stored.filter { $0.mac == mac }
    }

    /// An item whose result is unknown has to be checked first.
    func canSave(_ item: UUID) -> Bool {
        guard let entry = entries.first(where: { $0.item == item }) else { return true }
        if case .failed = entry.state { return true }
        return false
    }

    func save(_ files: [(item: UUID, name: String, data: Data)]) {
        guard folder != nil, usable else { return }
        for file in files where canSave(file.item) {
            entries.removeAll { $0.item == file.item }
            let entry = Entry(item: file.item, mac: mac, name: SafeFileName.clean(file.name), size: Int64(file.data.count))
            entries.append(entry)
            contents[entry.id] = file.data
        }
        advance()
    }

    func canRetry(_ entry: Entry) -> Bool { contents[entry.id] != nil && folder != nil && usable }

    /// Sends the whole file again, so it needs the same consent as the first time.
    /// False when the connection is metered and the person has to agree first.
    func retry(_ id: UUID, metered: Bool) -> Bool {
        guard let index = index(id), case .failed = entries[index].state, canRetry(entries[index]) else { return true }
        guard !metered else { return false }
        restart(index)
        advance()
        return true
    }

    func check(_ id: UUID) {
        guard let index = index(id), entries[index].state == .unknown else { return }
        let entry = entries[index]
        set(id, .checking)
        watch()
        if send?(.query(id: id, name: entry.name, size: entry.size, sha256: entry.sha256)) != true { set(id, .unknown) }
    }

    /// Bytes the Mac was told to commit can't be recalled, so that file keeps waiting for its receipt.
    func stop() {
        hashing?.cancel()
        hashing = nil
        cancelActive()
        failWaiting(.stopped)
    }

    private func failWaiting(_ reason: FileSaveFailure) {
        for entry in entries where entry.state == .waiting { set(entry.id, .failed(reason)) }
    }

    private func cancelActive() {
        guard let current = active, !current.finishing else { return }
        _ = send?(.cancel(id: current.id))
        watchdog?.cancel()
        active = nil
        set(current.id, .failed(.stopped))
    }

    /// Drops the row for a staged item the person removed.
    func remove(item: UUID) {
        guard let entry = entries.first(where: { $0.item == item }) else { return }
        if active?.id == entry.id { cancelActive() }
        dismiss(entry.id)
        advance()
    }

    func dismiss(_ id: UUID) {
        guard active?.id != id, let index = index(id), entries[index].state != .checking else { return }
        if entries[index].state == .unknown {
            entries[index].hidden = true
            persist()
            return
        }
        entries.removeAll { $0.id == id }
        contents[id] = nil
        resend.remove(id)
        persist()
    }

    /// Nil when the attachment ended.
    func receive(_ payload: Data?) {
        guard let payload else { disconnected(); return }
        guard let reply = try? JSONDecoder().decode(FileSaveReply.self, from: payload) else { return }
        switch reply {
        case .folder(let name, let usable):
            let approved = folder
            (folder, self.usable) = (name, name != nil && usable)
            // The person agreed to the folder named under the button, not to the next one.
            if name != approved || !self.usable {
                resend = []
                cancelActive()
                failWaiting(name == nil ? .off : usable ? .stopped : .folder)
            }
            advance()
        case .accept(let id):
            guard active?.id == id else { return }
            pump()
        case .ack(let id, let offset):
            guard active?.id == id else { return }
            guard active?.window.acknowledge(offset) == true else { stop(); return }
            pump()
        case .receipt(let id, let state, let name, let reason):
            settle(id, state, name, reason ?? .failed)
        }
    }

    private func advance() {
        guard active == nil, hashing == nil, folder != nil, usable,
              !entries.contains(where: { $0.state == .checking }),
              let entry = entries.first(where: { $0.state == .waiting }), let data = contents[entry.id] else { return }
        hashing = Task { [weak self] in
            let digest = await Task.detached(priority: .userInitiated) { FileTransfer.digest(data) }.value
            guard !Task.isCancelled, let self else { return }
            self.hashing = nil
            self.start(entry.id, data, digest)
        }
    }

    private func start(_ id: UUID, _ data: Data, _ digest: Data) {
        guard let index = index(id), entries[index].state == .waiting else { advance(); return }
        entries[index].sha256 = digest
        // The same contents may already have reached the Mac. Ask before sending them again.
        if let earlier = entries.first(where: {
            $0.id != id && $0.state == .unknown && $0.sha256 == digest && $0.size == entries[index].size
        }) {
            entries.removeAll { $0.id == earlier.id }
            contents[id] = nil
            contents[earlier.id] = data
            resend.insert(earlier.id)
            if let position = self.index(id) {
                entries[position].id = earlier.id
                entries[position].state = .unknown
            }
            persist()
            check(earlier.id)
            return
        }
        let entry = entries[index]
        active = Active(id: id, data: data, window: FileSendWindow(size: entry.size))
        set(id, .sending(percent: 0))
        watch()
        if send?(.offer(id: id, name: entry.name, size: entry.size, sha256: digest)) != true { disconnected() }
    }

    /// The link can close inside `send`, which ends the transfer before `send`
    /// returns. Read `active` again after each one.
    private func pump() {
        while let id = active?.id, let data = active?.data, let range = active?.window.next() {
            let bytes = data.subdata(in: data.startIndex + Int(range.lowerBound) ..< data.startIndex + Int(range.upperBound))
            guard send?(.chunk(id: id, offset: range.lowerBound, bytes: bytes)) == true else {
                disconnected()
                return
            }
        }
        guard let current = active else { return }
        let percent = current.window.size == 0 ? 100 : Int(current.window.acknowledged * 100 / current.window.size)
        if let index = index(current.id), entries[index].state != .sending(percent: percent) {
            entries[index].state = .sending(percent: percent)
        }
        watch()
        guard current.window.complete, !current.finishing else { return }
        active?.finishing = true
        // Remember it first. The app may not be running when the answer comes.
        persist()
        if send?(.finish(id: current.id)) != true { disconnected() }
    }

    private func settle(_ id: UUID, _ state: FileReceipt, _ name: String?, _ reason: FileSaveFailure) {
        guard let index = index(id), active?.id == id || entries[index].state == .checking else { return }
        let entry = entries[index]
        let sending = active?.id == id
        if sending { active = nil }
        watchdog?.cancel()
        let again = resend.remove(id) != nil
        switch state {
        case .saved:
            contents[id] = nil
            set(id, .saved(name: name ?? entry.name))
            announce?(String(localized: "Saved to the Mac as \(name ?? entry.name)."))
        case .notSaved where again:
            restart(index)
            persist()
        case .notSaved:
            set(id, .failed(reason))
            // The Mac withdrew or lost the folder. The next offer could reach a different one.
            // Stop covers the queue. View only leaves further sends without a reply.
            if sending, reason == .off || reason == .folder || reason == .blocked || reason == .stopped {
                failWaiting(reason)
            }
            announce?(String(localized: "\(entry.name) was not saved."))
        case .unknown:
            set(id, .unknown)
            announce?(String(localized: "It isn’t known whether \(entry.name) was saved."))
        }
        advance()
    }

    private func disconnected() {
        (folder, usable) = (nil, false)
        hashing?.cancel()
        hashing = nil
        watchdog?.cancel()
        let current = active
        active = nil
        for entry in entries {
            switch entry.state {
            case .sending: set(entry.id, current?.finishing == true ? .unknown : .failed(.disconnected))
            case .checking: set(entry.id, .unknown)
            case .waiting: set(entry.id, .failed(.disconnected))
            case .saved, .failed, .unknown: break
            }
        }
    }

    private func watch() {
        watchdog?.cancel()
        watchdog = Task { [weak self, patience] in
            do { try await Task.sleep(for: patience) } catch { return }
            guard let self else { return }
            if let current = self.active {
                if !current.finishing { _ = self.send?(.cancel(id: current.id)) }
                self.active = nil
                self.set(current.id, current.finishing ? .unknown : .failed(.disconnected))
            }
            for entry in self.entries where entry.state == .checking { self.set(entry.id, .unknown) }
            self.advance()
        }
    }

    private func restart(_ index: Int) {
        let old = entries[index].id
        let fresh = UUID()
        contents[fresh] = contents.removeValue(forKey: old)
        entries[index].id = fresh
        entries[index].date = Date()
        entries[index].state = .waiting
    }

    private func index(_ id: UUID) -> Int? { entries.firstIndex { $0.id == id } }

    private func set(_ id: UUID, _ state: Entry.State) {
        guard let index = index(id) else { return }
        entries[index].state = state
        persist()
    }

    // MARK: Unknown results

    private var stored: [Entry] {
        let all = defaults.data(forKey: Self.recordsKey).flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
        return all.filter { $0.date > Date().addingTimeInterval(-7 * 86_400) }
    }

    private func persist() {
        let uncertain = entries.filter {
            $0.state == .unknown || $0.state == .checking || (active?.id == $0.id && active?.finishing == true)
        }.map { entry in
            var copy = entry
            copy.state = .unknown
            return copy
        }
        let next = Array((stored.filter { $0.mac != mac } + uncertain).suffix(50))
        defaults.set(next.isEmpty ? nil : try? JSONEncoder().encode(next), forKey: Self.recordsKey)
    }
}

extension FileSaveFailure {
    var text: String {
        switch self {
        case .off: return String(localized: "Saving files is turned off on the Mac.")
        case .folder: return String(localized: "The Mac can’t write to its chosen folder.")
        case .space: return String(localized: "There isn’t enough space on the Mac.")
        case .damaged: return String(localized: "The file arrived damaged, so the Mac deleted it.")
        case .busy: return String(localized: "The Mac is receiving another file.")
        case .tooLarge: return String(localized: "Choose a smaller attachment. Each transfer can contain up to 50 MiB.")
        case .disconnected: return String(localized: "The connection ended before the whole file arrived.")
        case .stopped: return String(localized: "Stopped before the whole file arrived.")
        case .blocked: return String(localized: "The Mac’s owner turned on View only before the whole file arrived.")
        case .conflict, .failed: return String(localized: "The Mac couldn’t save this file.")
        }
    }
}

#if os(iOS)
import SwiftUI

/// Sits above the review tray. It stays while a result still needs attention.
struct FileSavePanel: View {
    @ObservedObject var saver: FileSaver
    @Binding var items: [PastePreviewItem]
    let mac: String
    let connected: Bool
    let metered: Bool
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var confirming = false
    /// The file to send again after the confirmation. Nil for the staged files.
    @State private var retrying: UUID?

    private var savable: [PastePreviewItem] { items.filter { saver.canSave($0.id) && !$0.isSending } }

    var body: some View {
        let offered = saver.folder != nil && !savable.isEmpty
        VStack(alignment: .leading, spacing: 10) {
            // Many results must not cover the picture.
            if saver.visible.count > (textSize.isAccessibilitySize ? 1 : 3) {
                ScrollView { rows }.frame(height: 200)
            } else { rows }
            if offered { offer }
        }
        .padding(saver.visible.isEmpty && !offered ? 0 : 12)
        .background {
            if !saver.visible.isEmpty || offered {
                RoundedRectangle(cornerRadius: 20).fill(.regularMaterial).keepsTouches()
            }
        }
        .environment(\.colorScheme, .dark)
        .onChange(of: saver.entries) { _, entries in
            for entry in entries {
                if case .saved = entry.state { items.removeAll { $0.id == entry.item } }
            }
        }
        .confirmationDialog("Send over cellular?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Send anyway") {
                if let retrying { _ = saver.retry(retrying, metered: false) } else { save() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You're on a metered connection — this may use significant data.")
        }
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(saver.visible) { entry in
                FileSaveRow(saver: saver, entry: entry, connected: connected) {
                    guard !saver.retry(entry.id, metered: metered) else { return }
                    (retrying, confirming) = (entry.id, true)
                }
            }
        }
    }

    private var offer: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                retrying = nil
                if metered { confirming = true } else { save() }
            } label: {
                Label("Save to Mac", systemImage: "tray.and.arrow.down")
                    .frame(maxWidth: .infinity, minHeight: 32)
            }
            .buttonStyle(.bordered)
            .disabled(!connected || !saver.usable || saver.busy)
            Group {
                if saver.usable, let folder = saver.folder { Text("Saves to \(folder) on \(mac).") }
                else { Text("The Mac can’t write to its chosen folder.") }
            }
            .font(.footnote).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func save() {
        saver.save(savable.map { item in
            (item.id, item.blob.filename.isEmpty ? item.displayName + ".png" : item.blob.filename, item.blob.data)
        })
    }
}

/// One file's progress or result, with what the person can do about it.
struct FileSaveRow: View {
    @ObservedObject var saver: FileSaver
    let entry: FileSaver.Entry
    let connected: Bool
    let retry: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            symbol
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name).font(.subheadline.weight(.medium)).lineLimit(1).truncationMode(.middle)
                Text(detail).font(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            actions
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    @ViewBuilder private var symbol: some View {
        switch entry.state {
        case .waiting, .sending, .checking: ProgressView().controlSize(.small)
        case .saved: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityHidden(true)
        case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(.red).accessibilityHidden(true)
        case .unknown: Image(systemName: "questionmark.circle.fill").foregroundStyle(.orange).accessibilityHidden(true)
        }
    }

    private var detail: String {
        switch entry.state {
        case .waiting: return String(localized: "Waiting…")
        case .sending(let percent):
            return percent < 100 ? String(localized: "Sending, \(percent)%") : String(localized: "Waiting for the Mac to confirm…")
        case .checking: return String(localized: "Checking…")
        case .saved(let name): return String(localized: "Saved as \(name)")
        case .unknown: return String(localized: "Unknown. The connection ended before the Mac answered.")
        case .failed(let reason): return String(localized: "Not saved. \(reason.text)")
        }
    }

    @ViewBuilder private var actions: some View {
        switch entry.state {
        case .waiting, .checking: EmptyView()
        case .sending(let percent):
            if percent < 100 { Button("Stop") { saver.stop() } }
        case .saved: close
        case .unknown:
            Button("Check") { saver.check(entry.id) }.disabled(!connected)
            close
        case .failed:
            if saver.canRetry(entry) { Button("Try again", action: retry).disabled(saver.busy) }
            close
        }
    }

    private var close: some View {
        Button { saver.dismiss(entry.id) } label: { Image(systemName: "xmark") }
            .accessibilityLabel("Dismiss \(entry.name)")
    }
}
#endif
