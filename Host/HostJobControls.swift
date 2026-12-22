import AppKit
import SwiftUI

struct HostJobControls: View {
    @ObservedObject var jobs: SharedJobFeature

    var body: some View {
        if let job = jobs.job {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Label(job.label, systemImage: "doc.badge.clock").font(.caption.weight(.medium)).lineLimit(1)
                    Text(job.fileName).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Text("Ends \(job.expires, style: .relative)").font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Stop sharing") { jobs.end() }.controlSize(.small)
            }
        } else {
            Button { JobSetupWindow.open(jobs) } label: { Label("Share a job’s output…", systemImage: "doc.badge.clock") }
        }
    }
}

/// A window of its own, because the menu closes as soon as a panel opens.
@MainActor
enum JobSetupWindow {
    private static var window: NSWindow?

    static func open(_ jobs: SharedJobFeature) {
        window?.close()
        let created = NSWindow(contentViewController: NSHostingController(rootView: JobSetupView(jobs: jobs) {
            window?.close()
            window = nil
        }))
        created.title = String(localized: "Share a job’s output")
        created.styleMask = [.titled, .closable]
        created.isReleasedWhenClosed = false
        created.center()
        window = created
        NSApp.activate()
        created.makeKeyAndOrderFront(nil)
    }
}

struct JobSetupView: View {
    static let command = "open \"fastport-host://job/finished\""

    let jobs: SharedJobFeature
    let close: () -> Void
    @State private var label = ""
    @State private var file: URL?
    @State private var hours = 8
    @State private var windows: [JobWindow] = []
    @State private var window: UUID?
    @State private var failed = false

    var body: some View {
        Form {
            TextField("Label", text: $label, prompt: Text("For example, Nightly render"))
            LabeledContent("Output file") {
                HStack {
                    if let file { Text(file.lastPathComponent).lineLimit(1).truncationMode(.middle) }
                    Button("Choose…", action: choose)
                }
            }
            Text("The file may not exist yet. The viewer sees only this file, never its folder.")
                .font(.caption).foregroundStyle(.secondary)
            Picker("Stop sharing after", selection: $hours) {
                ForEach([1, 8, 24], id: \.self) { Text("\($0) h").tag($0) }
            }
            if jobs.windows.allowed {
                Picker("Window", selection: $window) {
                    Text("None").tag(UUID?.none)
                    ForEach(windows) { Text(verbatim: "\($0.app): \($0.title)").tag(UUID?.some($0.id)) }
                }
                Text("The viewer can bring this window forward. Tabs in it can’t be told apart, and closing it ends this.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            LabeledContent("Report from a script") {
                HStack {
                    Text(verbatim: Self.command).font(.caption.monospaced()).textSelection(.enabled)
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(Self.command, forType: .string)
                    }
                }
            }
            Text("Use job/failed for a failure. FastPort shows it as reported by the job and never guesses that a job finished.")
                .font(.caption).foregroundStyle(.secondary)
            if failed { Text("This location can’t be shared. Choose another file.").foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Share", action: share).keyboardShortcut(.defaultAction).disabled(file == nil)
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { windows = jobs.windows.windows() }
    }

    /// A save panel, so a file that doesn't exist yet can be named. It creates nothing.
    private func choose() {
        let panel = NSSavePanel()
        panel.prompt = String(localized: "Choose")
        panel.message = String(localized: "Choose the file your job writes. Nothing is created or replaced now.")
        panel.nameFieldStringValue = file?.lastPathComponent ?? ""
        panel.directoryURL = file?.deletingLastPathComponent()
        if panel.runModal() == .OK, let url = panel.url { (file, failed) = (url, false) }
    }

    private func share() {
        guard let file else { return }
        if jobs.share(label: label, file: file, hours: hours, window: windows.first { $0.id == window }) { close() }
        else { failed = true }
    }
}
