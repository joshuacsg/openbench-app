import SwiftUI
import UIKit

/// Everything that would be shared, line by line. Nothing leaves the device
/// until the person copies or shares it.
struct SupportReportView: View {
    @State private var record: FailureRecord?
    @State private var removed: Set<SupportLine.ID> = []
    @State private var copied = false
    private let store: FailureStore
    private let app = SupportApp(device: UIDevice.current.userInterfaceIdiom == .pad ? .iPad : .iPhone)

    /// Keeps this record even if another failure arrives while it is open.
    init(record: FailureRecord?, store: FailureStore = FailureStore()) {
        _record = State(initialValue: record)
        self.store = store
    }

    var body: some View {
        Group {
            if let record { report(record) } else {
                ContentUnavailableView("No connection problem has been recorded.", systemImage: "checkmark.circle")
            }
        }
        .navigationTitle("Support report")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func report(_ record: FailureRecord) -> some View {
        let lines = SupportReport.lines(record, app: app)
        let text = SupportReport.text(lines, without: removed)
        return List {
            Section {
                Text(record.explanation()).font(.headline)
            }
            Section {
                ForEach(lines) { line in
                    Toggle(isOn: Binding(get: { !removed.contains(line.id) }, set: { keep in
                        copied = false
                        if keep { removed.remove(line.id) } else { removed.insert(line.id) }
                    })) {
                        Text(verbatim: line.text)
                            .strikethrough(removed.contains(line.id))
                            .foregroundStyle(removed.contains(line.id) ? .secondary : .primary)
                    }
                }
            } header: {
                Text("Included lines")
            } footer: {
                Text("Nothing is sent until you copy or share it. Mac names, addresses, file names and typed text are never included.")
            }
            Section {
                Button {
                    UIPasteboard.general.string = text
                    copied = true
                    UIAccessibility.post(notification: .announcement, argument: String(localized: "Report copied."))
                } label: {
                    Label(copied ? "Report copied." : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .disabled(text.isEmpty)
                ShareLink(item: text) { Label("Share…", systemImage: "square.and.arrow.up") }
                    .disabled(text.isEmpty)
                Button("Clear", role: .destructive) {
                    store.clear()
                    self.record = nil
                }
            }
        }
    }
}

/// The sentence and the action under a failed connection.
struct SupportReportPrompt: View {
    @EnvironmentObject private var recorder: FailureRecorder

    var body: some View {
        if let record = recorder.last {
            Text(record.explanation()).font(.callout)
            Button("Prepare report…") { recorder.open = record }.font(.callout)
        }
    }
}

/// Records failures for one open stream and presents the report above it, so a
/// retry that succeeds doesn't take the report away.
struct FailureRecording: ViewModifier {
    @ObservedObject var companion: ViewerCompanion
    let session: StreamSession
    @StateObject private var recorder = FailureRecorder()

    func body(content: Content) -> some View {
        content
            .onAppear {
                recorder.companion = { [weak companion] in
                    guard let companion else { return .init() }
                    return .init(ready: companion.ready, acceptsInput: companion.status.accessibility)
                }
                recorder.follow(session)
            }
            .onChange(of: companion.state) { _, state in
                recorder.companionChanged(state.failure, settled: state == .ready || state == .unpaired)
            }
            .sheet(isPresented: Binding(get: { recorder.open != nil }, set: { if !$0 { recorder.open = nil } })) {
                NavigationStack {
                    SupportReportView(record: recorder.open)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) { Button("Done") { recorder.open = nil } }
                        }
                }
            }
            .environmentObject(recorder)
    }
}

extension ViewerCompanion.State {
    var failure: FailureReason? {
        switch self {
        case .offline: .companionOffline
        case .busy: .companionBusy
        case .missingCertificate: .missingCertificate
        case .unpaired, .connecting, .ready: nil
        }
    }
}
