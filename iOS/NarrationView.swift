import SwiftUI
import UniformTypeIdentifiers

/// A take leaves the app as a WAV copy. The original is only read.
extension NarrationTake: Transferable {
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .wav) { take in
            let folder = URL.temporaryDirectory.appending(path: "SharedTakes", directoryHint: .isDirectory)
            // Earlier copies have been handed over by now.
            try? FileManager.default.removeItem(at: folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let copy = folder.appending(path: take.fileName)
            try take.exportWAV(to: copy)
            return SentTransferredFile(copy)
        }
    }

    var fileName: String {
        "Narration \(date.formatted(.verbatim("\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)).\(minute: .twoDigits).\(second: .twoDigits)", timeZone: .current, calendar: .init(identifier: .gregorian)))).wav"
    }
}

/// The Mac that takes can be saved to. The recorder outlives a session, so
/// there is none while no Mac is connected.
@MainActor
final class TakeDestination: ObservableObject {
    static let shared = TakeDestination()

    struct Mac {
        let name: String
        let saver: FileSaver
        let metered: () -> Bool
    }

    @Published var mac: Mac?
    /// What the results of a take's saves are filed under.
    private var items: [URL: UUID] = [:]

    func item(for take: NarrationTake) -> UUID {
        if let known = items[take.url] { return known }
        let item = UUID()
        items[take.url] = item
        return item
    }

    /// Sends a WAV copy with a receipt, like any file from the tray. False when it couldn't be read.
    func save(_ take: NarrationTake) async -> Bool {
        guard let saver = mac?.saver else { return false }
        let copy = try? await Task.detached(priority: .userInitiated) {
            let file = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).wav")
            defer { try? FileManager.default.removeItem(at: file) }
            try take.exportWAV(to: file)
            return try Data(contentsOf: file)
        }.value
        guard let copy else { return false }
        saver.save([(item(for: take), take.fileName, copy)])
        return true
    }
}

/// Floats over the stream and the host list, so Stop stays in reach when the
/// controls are collapsed or the session has closed.
struct NarrationOverlay: ViewModifier {
    @ObservedObject private var recorder = NarrationRecorder.shared
    @State private var frame = CGRect.zero

    func body(content: Content) -> some View {
        content
            .environment(\.narrationFrame, recorder.isOnScreen ? frame : .zero)
            .overlayPreferenceValue(ClearOfMessages.self) { clear in
                if recorder.isOnScreen {
                    // With no room left it goes to the top, away from the cards' buttons.
                    InFreeSpace(clear: clear, width: 444, fallback: .top) {
                        NarrationPanel(recorder: recorder).padding(12)
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame = $0 }
                    }
                }
            }
            // Locking the viewer removes this view and its Stop button.
            .onDisappear { recorder.stop(.locked) }
    }
}

struct NarrationPanel: View {
    @ObservedObject var recorder: NarrationRecorder
    @State private var confirmingDiscard = false
    @State private var showsTakes = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch recorder.phase {
            case .idle, .starting: ready
            case .recording: recording
            case .review(let take): review(take)
            }
            if let notice = recorder.notice {
                Text(notice).font(.footnote).fixedSize(horizontal: false, vertical: true)
            }
            if recorder.deniedMicrophone, let url = URL(string: UIApplication.openSettingsURLString) {
                Link("Open Settings", destination: url).font(.footnote.weight(.semibold))
            }
        }
        .padding(14)
        .frame(maxWidth: 420, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
        .keepsTouches()
        .shadow(color: .black.opacity(0.3), radius: 12, y: 4)
        .environment(\.colorScheme, .dark)
        .foregroundStyle(.white)
        .sheet(isPresented: $showsTakes) {
            NavigationStack {
                NarrationTakesView()
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showsTakes = false } } }
            }
        }
    }

    private var ready: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Record narration").font(.headline)
                Spacer()
                Button { recorder.close() } label: {
                    Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
            }
            Text("Takes stay on this device until you delete them.")
                .font(.footnote).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button { recorder.start() } label: { Label("Record", systemImage: "record.circle") }
                    .buttonStyle(.borderedProminent).tint(.red)
                    .disabled(recorder.phase == .starting)
                Spacer()
                if !recorder.takes.isEmpty {
                    Button("Takes") { showsTakes = true }.buttonStyle(.bordered)
                }
            }
        }
    }

    private var recording: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Circle().fill(.red).frame(width: 10, height: 10).accessibilityHidden(true)
                    Text(verbatim: NarrationRecorder.clock(recorder.elapsed)).font(.headline).monospacedDigit()
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Recording")
                .accessibilityValue(NarrationRecorder.clock(recorder.elapsed))
                Capsule().fill(.white.opacity(0.2)).frame(height: 6)
                    .overlay(alignment: .leading) {
                        GeometryReader { geo in
                            Capsule().fill(recorder.level > 0.98 ? .red : .green)
                                .frame(width: geo.size.width * CGFloat(recorder.level))
                        }
                    }
                    .accessibilityHidden(true)
            }
            Button { recorder.stop() } label: {
                Label("Stop", systemImage: "stop.fill").font(.headline).frame(minHeight: 32)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
        }
    }

    private func review(_ take: NarrationTake) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: NarrationRecorder.clock(Int(take.duration))).font(.headline).monospacedDigit()
            ViewThatFits(in: .horizontal) {
                HStack { reviewButtons(take) }
                VStack(alignment: .leading) { reviewButtons(take) }
            }
        }
    }

    @ViewBuilder private func reviewButtons(_ take: NarrationTake) -> some View {
        PlayTakeButton(recorder: recorder, take: take).buttonStyle(.bordered)
        Button("Keep") { recorder.keep() }.buttonStyle(.borderedProminent)
        Button("Discard", role: .destructive) { confirmingDiscard = true }.buttonStyle(.bordered)
            .confirmationDialog("Discard this take?", isPresented: $confirmingDiscard, titleVisibility: .visible) {
                Button("Discard", role: .destructive) { recorder.delete(take) }
                Button("Cancel", role: .cancel) {}
            }
    }
}

private struct PlayTakeButton: View {
    @ObservedObject var recorder: NarrationRecorder
    let take: NarrationTake

    var body: some View {
        let playing = recorder.playing == take.url
        Button { recorder.togglePlayback(take) } label: {
            Label(playing ? "Stop" : "Play", systemImage: playing ? "stop.fill" : "play.fill")
        }
    }
}

struct NarrationTakesView: View {
    @ObservedObject private var recorder = NarrationRecorder.shared
    @ObservedObject private var destination = TakeDestination.shared
    @State private var deleting: NarrationTake?

    var body: some View {
        List {
            if let notice = recorder.notice { Text(notice).font(.footnote) }
            ForEach(recorder.takes) { take in
                VStack(alignment: .leading, spacing: 8) {
                    Text(take.date.formatted(date: .abbreviated, time: .shortened)).font(.headline)
                    HStack(spacing: 6) {
                        if take.recovered { Text("Recovered take") }
                        Text(verbatim: NarrationRecorder.clock(Int(take.duration)))
                        Text(Int64(take.bytes), format: .byteCount(style: .file))
                    }
                    .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                    HStack(spacing: 20) {
                        PlayTakeButton(recorder: recorder, take: take)
                        ShareLink(item: take, preview: SharePreview(take.fileName))
                        Spacer()
                        Button(role: .destructive) { deleting = take } label: { Label("Remove", systemImage: "trash") }
                            .confirmationDialog("Discard this take?", isPresented: Binding(
                                get: { deleting?.id == take.id }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
                                Button("Discard", role: .destructive) { recorder.delete(take) }
                                Button("Cancel", role: .cancel) {}
                            }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .frame(minHeight: 44)
                    if let mac = destination.mac { SaveTakeRow(saver: mac.saver, mac: mac, take: take) }
                }
            }
        }
        .overlay {
            if recorder.takes.isEmpty { ContentUnavailableView("No takes", systemImage: "waveform") }
        }
        .navigationTitle("Takes")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { recorder.refresh() }
        .onDisappear { recorder.stopPlaying() }
    }
}

/// Shown only while the paired Mac has a folder for files from this device.
private struct SaveTakeRow: View {
    @ObservedObject var saver: FileSaver
    let mac: TakeDestination.Mac
    let take: NarrationTake
    @State private var confirming = false
    @State private var reading = false
    @State private var unreadable = false

    private var entry: FileSaver.Entry? {
        let item = TakeDestination.shared.item(for: take)
        return saver.visible.last { $0.item == item }
    }
    private var tooLarge: Bool { Int64(take.bytes) > FileTransfer.saveLimit }

    var body: some View {
        if let entry {
            FileSaveRow(saver: saver, entry: entry, connected: saver.folder != nil) {
                if !saver.retry(entry.id, metered: mac.metered()) { confirming = true }
            }
            .modifier(MeteredQuestion(isPresented: $confirming) { _ = saver.retry(entry.id, metered: false) })
        } else if let folder = saver.folder {
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    if mac.metered() { confirming = true } else { save() }
                } label: {
                    Label("Save to Mac", systemImage: "tray.and.arrow.down").frame(minHeight: 32)
                }
                .buttonStyle(.bordered)
                .disabled(!saver.usable || saver.busy || reading || tooLarge)
                .modifier(MeteredQuestion(isPresented: $confirming, send: save))
                Group {
                    if tooLarge { Text("This take is over 50 MiB, too large to save to the Mac. Share it instead.") }
                    else if unreadable { Text("This take couldn’t be read.") }
                    else if saver.usable { Text("Saves to \(folder) on \(mac.name).") }
                    else { Text("The Mac can’t write to its chosen folder.") }
                }
                .font(.footnote).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func save() {
        reading = true
        Task {
            unreadable = await !TakeDestination.shared.save(take)
            reading = false
        }
    }
}

private struct MeteredQuestion: ViewModifier {
    @Binding var isPresented: Bool
    let send: () -> Void

    func body(content: Content) -> some View {
        content.confirmationDialog("Send over cellular?", isPresented: $isPresented, titleVisibility: .visible) {
            Button("Send anyway", action: send)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You're on a metered connection — this may use significant data.")
        }
    }
}
