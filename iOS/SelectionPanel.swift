import SwiftUI

/// Moves one end of the Mac's selection a step at a time. Knows only a count
/// and an outcome, never the text.
@MainActor
final class SelectionAdjuster: ObservableObject {
    typealias Message = TextSelectionMessage

    @Published private(set) var isOpen = false
    @Published var edge = Message.Edge.end
    @Published private(set) var count: Int?
    @Published private(set) var note: String?
    @Published private(set) var waiting = false
    /// Changes when a step had nowhere to go.
    @Published private(set) var limits = 0
    /// Someone changed the selection on the Mac. A button that is still held
    /// must not move the new one, so steps wait for `resume()`.
    @Published private(set) var changed = false
    @Published private var token: UUID?

    private var send: ((Message.Request) -> Bool)?
    private var request: UUID?
    private var sequence = 0
    private var timeout: Task<Void, Never>?
    private let patience: Duration

    var ready: Bool { token != nil && !changed }

    init(patience: Duration = .seconds(3)) { self.patience = patience }

    func connect(_ send: @escaping (Message.Request) -> Bool) { self.send = send }

    func open() {
        isOpen = true
        edge = .end
        begin()
    }

    /// Leaves the selection on the Mac as it is.
    func close() {
        if let token { _ = send?(.end(token: token)) }
        reset()
        isOpen = false
    }

    private func reset() {
        timeout?.cancel()
        token = nil
        request = nil
        waiting = false
        changed = false
        count = nil
        note = nil
    }

    /// The person saw the new selection and wants to adjust it.
    func resume() {
        guard changed else { return }
        changed = false
        note = nil
    }

    func begin() {
        if let token { _ = send?(.end(token: token)) }
        reset()
        let id = UUID()
        ask(.begin(id: id), id)
    }

    /// One step per confirmed answer. A held button can't queue more.
    func step(_ unit: Message.Unit, forward: Bool) {
        guard isOpen, ready, !waiting, let token else { return }
        let id = UUID()
        sequence += 1
        ask(.adjust(id: id, token: token, sequence: sequence, edge: edge, unit: unit, forward: forward), id)
    }

    private func ask(_ message: Message.Request, _ id: UUID) {
        request = id
        waiting = true
        guard send?(message) == true else { return stop(String(localized: "This text field isn’t available right now.")) }
        timeout?.cancel()
        timeout = Task { [weak self, patience] in
            do { try await Task.sleep(for: patience) } catch { return }
            guard let self, self.request == id else { return }
            self.stop(String(localized: "The Mac didn’t answer. Check the picture."))
        }
    }

    private func stop(_ text: String) {
        reset()
        note = text
        ViewerSpeech.announce(text)
    }

    /// Nil when the attachment to the Mac ended.
    func receive(_ payload: Data?) {
        guard let payload else {
            reset()
            isOpen = false
            return
        }
        guard isOpen, let state = try? JSONDecoder().decode(Message.State.self, from: payload),
              state.id == request else { return }
        timeout?.cancel()
        request = nil
        waiting = false
        token = state.token
        sequence = state.sequence
        count = state.count
        note = nil
        switch state.outcome {
        case .ready, .moved: ViewerSpeech.announce(status)
        case .limit: limits += 1
        case .selectionChanged:
            changed = token != nil
            note = String(localized: "The selection changed on the Mac. Tap again to adjust it.")
            ViewerSpeech.announce("\(note ?? "") \(status)")
        case .noSelection: stop(String(localized: "Select some text first."))
        case .fieldChanged: stop(String(localized: "The text field changed."))
        case .unsupported: stop(String(localized: "This app doesn’t support adjusting a selection."))
        case .mismatch: stop(String(localized: "This app changed the selection differently. Check the picture."))
        case .unavailable: stop(String(localized: "This text field isn’t available right now."))
        }
    }

    var status: String {
        guard token != nil else { return "" }
        guard let count else { return String(localized: "Characters not counted") }
        return String(localized: "Characters selected: \(count)")
    }
}

#if os(iOS)
extension SelectionAdjuster {
    func connect(_ companion: ViewerCompanion) {
        connect { [weak companion] in companion?.send($0, to: Message.feature, acting: $0.acts) == true }
        companion.onFeature(Message.feature) { [weak self] in self?.receive($0) }
    }
}

struct SelectionPanel: View {
    @ObservedObject var model: SelectionAdjuster

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("Adjust selection").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button(action: model.close) {
                    Text("Done").font(.headline).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
            }
            Picker("Adjust selection", selection: $model.edge) {
                Text("Start of selection").tag(TextSelectionMessage.Edge.start)
                Text("End of selection").tag(TextSelectionMessage.Edge.end)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            HStack(spacing: 8) {
                step("Previous word", "chevron.backward.2", .word, forward: false)
                step("Previous character", "chevron.backward", .character, forward: false)
                step("Next character", "chevron.forward", .character, forward: true)
                step("Next word", "chevron.forward.2", .word, forward: true)
            }
            .buttonRepeatBehavior(.enabled)
            .disabled(!model.ready)
            if let note = model.note {
                Text(note).font(.callout).multilineTextAlignment(.center).frame(maxWidth: .infinity)
            }
            if model.ready || model.changed {
                Text(model.status).font(.callout).monospacedDigit().foregroundStyle(.secondary)
            }
            if model.changed {
                Button("Adjust selection", action: model.resume).buttonStyle(.bordered).controlSize(.large)
            } else if !model.ready && !model.waiting {
                Button("Check again", action: model.begin).buttonStyle(.bordered).controlSize(.large)
            }
        }
        .padding(16)
        .frame(maxWidth: 460)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
        .keepsTouches()
        .padding(12)
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
        .sensoryFeedback(.impact(weight: .light), trigger: model.limits)
        .accessibilityElement(children: .contain)
        .accessibilityAction(.escape, model.close)
    }

    private func step(_ title: LocalizedStringKey, _ symbol: String, _ unit: TextSelectionMessage.Unit,
                      forward: Bool) -> some View {
        Button { model.step(unit, forward: forward) } label: {
            VStack(spacing: 4) {
                Image(systemName: symbol).font(.title2.weight(.semibold))
                Group {
                    if unit == .word { Text("Word") } else { Text("Character") }
                }
                .font(.caption).lineLimit(1).minimumScaleFactor(0.6)
            }
            .frame(maxWidth: .infinity, minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(title)
    }
}
#endif
