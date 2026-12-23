#if canImport(UIKit)
import SwiftUI

struct DictationHistoryView: View {
    @ObservedObject var history: DictationHistory
    let draftIsEmpty: Bool
    let choose: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var replacement: DictationEntry?
    @State private var confirmClear = false

    private var results: [DictationEntry] {
        search.isEmpty ? history.entries : history.entries.filter { $0.text.localizedStandardContains(search) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Keep history", selection: Binding(get: { history.retention }, set: history.keep)) {
                        ForEach(HistoryRetention.allCases) { Text($0.title).tag($0) }
                    }
                } footer: {
                    Text("Stored only on this device and left out of backups. FastPort never sends history to a Mac.")
                }
                if history.failed {
                    Label("Couldn’t update dictation history.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                Section {
                    ForEach(results) { entry in
                        Button {
                            if draftIsEmpty { use(entry) } else { replacement = entry }
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(entry.text).lineLimit(2).foregroundStyle(.primary)
                                Text(entry.date, format: .relative(presentation: .named))
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .privacySensitive()
                        .confirmationDialog("Replace your draft?", isPresented: Binding(
                            get: { replacement?.id == entry.id }, set: { if !$0 { replacement = nil } }),
                            titleVisibility: .visible) {
                            Button("Replace", role: .destructive) { use(entry) }
                            Button("Cancel", role: .cancel) {}
                        }
                    }
                    .onDelete { offsets in history.remove(Set(offsets.map { results[$0].id })) }
                } footer: {
                    if history.entries.isEmpty { Text("Dictated drafts appear here after you send them.") }
                    else if results.isEmpty { Text("No matching drafts.") }
                }
                if !history.entries.isEmpty {
                    Section {
                        Button("Clear history", role: .destructive) { confirmClear = true }
                            .confirmationDialog("Delete all dictation history on this device?",
                                                isPresented: $confirmClear, titleVisibility: .visible) {
                                Button("Clear history", role: .destructive) { history.clear() }
                                Button("Cancel", role: .cancel) {}
                            }
                    }
                }
            }
            .searchable(text: $search)
            .navigationTitle("Dictation history")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onAppear { history.refresh() }
            .onReceive(NotificationCenter.default.publisher(
                for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in history.refresh() }
        }
    }

    private func use(_ entry: DictationEntry) {
        choose(entry.text)
        dismiss()
    }
}

private extension HistoryRetention {
    var title: LocalizedStringKey {
        switch self {
        case .session: "This session"
        case .day: "1 day"
        case .week: "7 days"
        case .month: "30 days"
        }
    }
}
#endif
