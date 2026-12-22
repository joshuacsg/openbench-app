// The one output file the Mac's owner shared, with only what is known about it.
import Combine
import Foundation

@MainActor
final class SharedJobModel: ObservableObject {
    static let feature = "job-output"

    @Published private(set) var job: SharedJobStatus?
    @Published private(set) var ended = false
    @Published private(set) var windowClosed = false
    /// Raised once when the Mac brought the window forward.
    @Published var windowShown = false
    private(set) var receivedAt = Date()

    var send: ((SharedJobRequest) -> Bool)?

    func refresh() { _ = send?(.refresh) }

    func requestFile() -> Bool { job.map { send?(.requestFile(id: $0.id)) == true } ?? false }

    func showWindow() {
        windowClosed = false
        if let job { _ = send?(.showWindow(id: job.id)) }
    }

    func receive(_ payload: Data?) {
        guard let payload else { job = nil; windowClosed = false; return }
        guard let reply = try? JSONDecoder().decode(SharedJobReply.self, from: payload) else { return }
        switch reply {
        case .job(let status):
            if status.id != job?.id { windowClosed = false }
            receivedAt = Date()
            ended = false
            job = status
        case .ended(let id):
            // An answer about another job says nothing about this one.
            guard id == nil || id == job?.id else { return }
            if job != nil { ended = true }
            job = nil
        case .windowResult(let id, let shown):
            guard id == job?.id else { return }
            windowShown = shown
            windowClosed = !shown
        }
    }

    /// Seconds since the Mac saw the last change, or nil without a file.
    func quiet(at now: Date) -> TimeInterval? {
        guard let job, job.file == .ready, let quiet = job.quiet else { return nil }
        return quiet + max(0, now.timeIntervalSince(receivedAt))
    }

    /// Silence is never described as the end of the job. Only its own report is.
    func line(at now: Date) -> String {
        guard let job else { return String(localized: "Sharing for this job has ended.") }
        if job.file == .ready, job.changedAfterReport, job.report == .finished {
            return String(localized: "Changed after the job reported finished.")
        }
        var report: String?
        if let kind = job.report, let at = job.reportedAt {
            let time = at.formatted(date: .omitted, time: .shortened)
            report = kind == .finished ? String(localized: "The job reported it finished at \(time).")
                : String(localized: "The job reported it failed at \(time).")
        }
        if let report, job.file == .ready, !job.changedAfterReport { return report }
        // A job can fail without leaving a file, so its report is shown with the file's state.
        return [report, state(job, at: now)].compactMap { $0 }.joined(separator: "\n")
    }

    private func state(_ job: SharedJobStatus, at now: Date) -> String {
        switch job.file {
        case .none: return String(localized: "No file yet.")
        case .removed: return String(localized: "The file is no longer there.")
        case .refused: return String(localized: "This kind of item can’t be sent.")
        case .unavailable: return String(localized: "The Mac can’t open the folder of this file.")
        case .ready: break
        }
        let seconds = quiet(at: now) ?? 0
        let elapsed = DateComponentsFormatter()
        elapsed.unitsStyle = .full
        elapsed.maximumUnitCount = 1
        elapsed.allowedUnits = [.day, .hour, .minute, .second]
        let text = elapsed.string(from: max(1, seconds)) ?? ""
        return seconds < 60 ? String(localized: "Last change: \(text) ago.")
            : String(localized: "No change for \(text). The job may still be running.")
    }
}

#if os(iOS)
import SwiftUI

/// One row in the companion sheet, shown only while something is shared.
struct SharedJobLink: View {
    @ObservedObject var model: SharedJobModel
    let fetcher: FileFetcher
    let mac: String
    let metered: Bool
    let close: () -> Void

    var body: some View {
        if model.job != nil || model.ended {
            Section {
                NavigationLink {
                    SharedJobView(model: model, fetcher: fetcher, mac: mac, metered: metered, close: close)
                } label: {
                    LabeledContent {
                        Text(model.job?.label ?? "").lineLimit(1)
                    } label: { Label("Shared job", systemImage: "doc.badge.clock") }
                }
            }
        }
    }
}

struct SharedJobView: View {
    @ObservedObject var model: SharedJobModel
    let fetcher: FileFetcher
    let mac: String
    let metered: Bool
    let close: () -> Void
    @State private var fetching = false
    @State private var changing = false

    var body: some View {
        Form {
            if let job = model.job {
                Section {
                    LabeledContent("Job", value: job.label)
                    LabeledContent("File", value: job.fileName)
                    if let size = job.size {
                        LabeledContent("Size", value: ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                    }
                    if let modified = job.modified {
                        LabeledContent("Modified", value: modified.formatted(date: .abbreviated, time: .standard))
                    }
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(model.line(at: context.date)).fixedSize(horizontal: false, vertical: true)
                    }
                } footer: {
                    if job.report != nil { Text("Reported by the job. FastPort did not check it.") }
                }
                Section {
                    if job.file == .ready {
                        Button {
                            if (model.quiet(at: Date()) ?? 0) < 10 { changing = true } else { get() }
                        } label: { Label("Get original", systemImage: "arrow.down.doc") }
                        .confirmationDialog("This file is still changing.", isPresented: $changing, titleVisibility: .visible) {
                            Button("Try anyway") { get() }
                            Button("Wait", role: .cancel) {}
                        }
                    }
                    if job.hasWindow {
                        Button { model.showWindow() } label: { Label("Show window on Mac", systemImage: "macwindow") }
                    }
                    if model.windowClosed { Text("That window is closed.").foregroundStyle(.orange) }
                }
            } else {
                Text("Sharing for this job has ended.")
            }
        }
        .navigationTitle("Shared job")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { model.refresh() }
        .onChange(of: model.windowShown) { _, shown in
            guard shown else { return }
            model.windowShown = false
            close()
        }
        .sheet(isPresented: $fetching, onDismiss: fetcher.close) {
            FileFetchView(fetcher: fetcher, mac: mac, metered: metered) { fetcher.ask(model.requestFile) }
        }
    }

    private func get() {
        fetcher.ask(model.requestFile)
        fetching = true
    }
}
#endif
