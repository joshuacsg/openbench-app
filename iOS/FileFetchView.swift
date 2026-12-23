// Brings one reviewed file back from the Mac into a temporary, verified copy.
import Combine
import CryptoKit
import Foundation

@MainActor
final class FileFetcher: ObservableObject {
    static let feature = "file-fetch"

    enum Phase: Equatable {
        case idle, asking, review(FileOffer), receiving(FileOffer, percent: Int), ready(FileOffer, URL), failed(FileRefusal)
    }

    private struct Partial {
        let offer: FileOffer
        let url: URL
        let handle: FileHandle
        var received: Int64 = 0
        var hash = SHA256()
    }

    @Published private(set) var phase: Phase = .idle
    /// The Mac's owner allows requests for Finder's selection.
    @Published private(set) var offered = false

    var send: ((FileFetchRequest) -> Bool)?
    var announce: ((String) -> Void)?

    private let folder: URL
    private let patience: Duration
    private var partial: Partial?
    private var watchdog: Task<Void, Never>?

    init(folder: URL = FileManager.default.temporaryDirectory.appendingPathComponent("files-from-mac", isDirectory: true),
         patience: Duration = .seconds(30)) {
        self.folder = folder
        self.patience = patience
        // Copies from an earlier launch were never saved anywhere on purpose.
        try? FileManager.default.removeItem(at: folder)
    }

    /// The caller sends the request that leads to an offer, because a shared
    /// job asks on its own channel.
    func ask(_ request: () -> Bool) {
        guard partial == nil else { return }
        discard()
        phase = .asking
        watch(.unreadable)
        if !request() { fail(.disconnected) }
    }

    func askForSelection() { ask { send?(.request) == true } }

    func confirm() {
        guard case .review(let offer) = phase else { return }
        let space = try? FileManager.default.temporaryDirectory.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        if let free = space?.volumeAvailableCapacity, Int64(free) < offer.size + 1_048_576 { fail(.space); return }
        do {
            let place = folder.appendingPathComponent(offer.id.uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
            let url = place.appendingPathComponent(SafeFileName.clean(offer.name), isDirectory: false)
            var attributes: [FileAttributeKey: Any] = [:]
#if os(iOS)
            attributes[.protectionKey] = FileProtectionType.completeUnlessOpen
#endif
            guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: attributes) else {
                throw CocoaError(.fileWriteUnknown)
            }
            partial = Partial(offer: offer, url: url, handle: try FileHandle(forWritingTo: url))
        } catch { fail(.space); return }
        phase = .receiving(offer, percent: 0)
        watch(.disconnected)
        if send?(.confirm(id: offer.id)) != true { fail(.disconnected) }
    }

    /// Stop, Cancel and closing the sheet all end here. Nothing is kept.
    func close() {
        switch phase {
        case .review(let offer), .receiving(let offer, _): _ = send?(.cancel(id: offer.id))
        case .idle, .asking, .ready, .failed: break
        }
        discard()
        phase = .idle
    }

    /// Nil when the attachment ended. A finished copy no longer needs the Mac.
    func receive(_ payload: Data?) {
        guard let payload else {
            offered = false
            switch phase {
            case .asking, .review, .receiving: fail(.disconnected)
            case .idle, .ready, .failed: break
            }
            return
        }
        guard let reply = try? JSONDecoder().decode(FileFetchReply.self, from: payload) else { return }
        switch reply {
        case .available(let finder): offered = finder
        case .offer(let offer):
            guard phase == .asking, (0...FileTransfer.fetchLimit).contains(offer.size) else { return }
            phase = .review(offer)
            watch(.expired, after: .seconds(max(1, offer.lifetime)))
        case .refused(let reason):
            if phase == .asking { fail(reason) }
        case .chunk(let id, let offset, let bytes): write(id, offset, bytes)
        case .finish(let id, let sha256): finish(id, sha256)
        case .aborted(let id, let reason):
            switch phase {
            case .review(let offer), .receiving(let offer, _): if offer.id == id { fail(reason) }
            case .idle, .asking, .ready, .failed: break
            }
        }
    }

    private func write(_ id: UUID, _ offset: Int64, _ bytes: Data) {
        guard let current = partial, current.offer.id == id else { return }
        guard offset == current.received, !bytes.isEmpty,
              offset + Int64(bytes.count) <= current.offer.size else { reject(.damaged); return }
        do { try current.handle.write(contentsOf: bytes) } catch { reject(.space); return }
        partial?.hash.update(data: bytes)
        partial?.received += Int64(bytes.count)
        let received = offset + Int64(bytes.count)
        guard send?(.ack(id: id, offset: received)) == true else { fail(.disconnected); return }
        // The link can close inside `send`, which has already ended this transfer.
        guard partial?.offer.id == id else { return }
        let percent = Int(received * 100 / max(1, current.offer.size))
        if phase != .receiving(current.offer, percent: percent) { phase = .receiving(current.offer, percent: percent) }
        watch(.disconnected)
    }

    private func finish(_ id: UUID, _ sha256: Data) {
        guard let current = partial, current.offer.id == id else { return }
        guard current.received == current.offer.size, Data(current.hash.finalize()) == sha256,
              (try? current.handle.close()) != nil else { fail(.damaged); return }
        partial = nil
        watchdog?.cancel()
        phase = .ready(current.offer, current.url)
        announce?(String(localized: "\(current.offer.name) arrived."))
    }

    private func reject(_ reason: FileRefusal) {
        if let id = partial?.offer.id { _ = send?(.cancel(id: id)) }
        fail(reason)
    }

    private func fail(_ reason: FileRefusal) {
        discard()
        phase = .failed(reason)
        announce?(reason.text)
    }

    private func discard() {
        watchdog?.cancel()
        try? partial?.handle.close()
        partial = nil
        try? FileManager.default.removeItem(at: folder)
    }

    private func watch(_ reason: FileRefusal, after delay: Duration? = nil) {
        watchdog?.cancel()
        watchdog = Task { [weak self, patience] in
            do { try await Task.sleep(for: delay ?? patience) } catch { return }
            self?.reject(reason)
        }
    }
}

extension FileRefusal {
    var text: String {
        switch self {
        case .off: return String(localized: "The Mac no longer allows file requests.")
        case .nothingSelected: return String(localized: "Select one file in Finder on the Mac first.")
        case .severalSelected: return String(localized: "Select only one file.")
        case .unsupported: return String(localized: "This kind of item can’t be sent.")
        case .notDownloaded: return String(localized: "Download this file on the Mac first.")
        case .tooLarge: return String(localized: "This file is larger than 500 MB.")
        case .permission:
            return String(localized: "Allow FastPort Host to control Finder in System Settings ▸ Privacy & Security ▸ Automation.")
        case .selectionChanged: return String(localized: "The selection in Finder changed. Review the file again.")
        case .changed: return String(localized: "The file changed while it was being sent. Try again.")
        case .expired: return String(localized: "This offer expired. Review the file again.")
        case .busy: return String(localized: "The Mac is still sending another file.")
        case .missing: return String(localized: "The file is no longer there.")
        case .ended: return String(localized: "Sharing for this job has ended.")
        case .stopped: return String(localized: "The transfer was stopped.")
        case .unreadable: return String(localized: "The Mac couldn’t read this file.")
        case .disconnected: return String(localized: "The connection ended before the whole file arrived.")
        case .blocked: return String(localized: "The Mac’s owner turned on View only before the whole file arrived.")
        case .damaged: return String(localized: "The file arrived damaged and was deleted.")
        case .space: return String(localized: "There isn’t enough space on this device.")
        }
    }
}

#if os(iOS)
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// The system exporter copies from this file. It never loads the contents into memory at once.
private struct FetchedDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.data]
    let url: URL
    init(url: URL) { self.url = url }
    init(configuration: ReadConfiguration) throws { throw CocoaError(.featureUnsupported) }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { try FileWrapper(url: url) }
}

/// Whoever presents this closes the fetcher when the sheet is dismissed. The
/// view may disappear behind a full-screen preview while the copy is in use.
struct FileFetchView: View {
    @ObservedObject var fetcher: FileFetcher
    let mac: String
    let metered: Bool
    /// Starts over with the same source: Finder's selection or a shared job.
    let again: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var confirming = false
    @State private var preview: URL?
    @State private var exporting = false
    @State private var exportFailed = false

    var body: some View {
        NavigationStack {
            Form { content }
                .navigationTitle("File from Mac")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        if case .ready = fetcher.phase { Button("Done") { dismiss() } }
                        else { Button("Cancel") { dismiss() } }
                    }
                }
        }
        .presentationDetents([.medium, .large])
        // At half height iOS lets the picture shine through, which makes the details hard to read.
        .presentationBackground(Color(uiColor: .systemGroupedBackground))
        .interactiveDismissDisabled(receiving)
        .quickLookPreview($preview)
        .fileExporter(isPresented: $exporting, document: copy.map(FetchedDocument.init), contentType: .data,
                      defaultFilename: copy?.lastPathComponent) { result in
            if case .failure = result { exportFailed = true }
        }
        .alert("Couldn’t save the file.", isPresented: $exportFailed) { Button("OK") {} }
    }

    private var copy: URL? {
        if case .ready(_, let url) = fetcher.phase { return url }
        return nil
    }

    private var receiving: Bool {
        if case .receiving = fetcher.phase { return true }
        return false
    }

    @ViewBuilder private var content: some View {
        switch fetcher.phase {
        case .idle, .asking:
            HStack(spacing: 12) { ProgressView(); Text("Asking the Mac…") }
        case .review(let offer):
            details(offer)
            Section {
                Button("Get file") {
                    if metered || offer.size > FileTransfer.saveLimit { confirming = true } else { fetcher.confirm() }
                }
                .frame(maxWidth: .infinity)
                .confirmationDialog("This will download \(size(offer)).", isPresented: $confirming, titleVisibility: .visible) {
                    Button("Get file") { fetcher.confirm() }
                    Button("Cancel", role: .cancel) {}
                }
            } footer: { Text("Nothing has been sent yet. The Mac keeps this offer open for one minute.") }
        case .receiving(let offer, let percent):
            details(offer)
            Section {
                ProgressView(value: Double(percent), total: 100) {
                    Text("Receiving, \(percent)%").monospacedDigit()
                }
                Button("Stop", role: .destructive) { dismiss() }.frame(maxWidth: .infinity)
            }
        case .ready(let offer, let url):
            details(offer)
            Section {
                Button { preview = url } label: { Label("Preview", systemImage: "eye") }
                Button { exporting = true } label: { Label("Save to Files…", systemImage: "folder") }
                ShareLink(item: url) { Label("Share…", systemImage: "square.and.arrow.up") }
            } footer: { Text("This copy matches the file on the Mac. It is deleted when you close this sheet.") }
        case .failed(let reason):
            Section {
                Label(reason.text, systemImage: "exclamationmark.triangle")
                    .fixedSize(horizontal: false, vertical: true)
                Button("Try again", action: again).frame(maxWidth: .infinity)
            }
        }
    }

    private func details(_ offer: FileOffer) -> some View {
        Section {
            Label(offer.name, systemImage: "doc").font(.headline)
            LabeledContent("Kind", value: UTType(offer.type)?.localizedDescription ?? offer.type)
            LabeledContent("Size", value: size(offer))
            LabeledContent("Modified", value: offer.modified.formatted(date: .abbreviated, time: .shortened))
            LabeledContent("Mac", value: mac)
        }
    }

    private func size(_ offer: FileOffer) -> String {
        ByteCountFormatter.string(fromByteCount: offer.size, countStyle: .file)
    }
}
#endif
