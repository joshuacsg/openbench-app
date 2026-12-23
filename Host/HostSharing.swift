import Combine
import CoreGraphics
import Foundation

/// Keeps the "Sharing now" section and the last summary current, whether or
/// not the menu is open.
@MainActor
final class HostSharing: ObservableObject {
    @Published private(set) var state = SharingState()
    @Published private(set) var log: SharingLog
    @Published private(set) var stops = SharingStops()

    private unowned let manager: HostManager
    private let files: HostFileTransfers
    private let cover: ScreenCoverController
    private let defaults: UserDefaults
    private var subscriptions = Set<AnyCancellable>()
    private var refreshing = false
    private var checking: Task<Void, Never>?

    /// Tests pass their own files and screens.
    init(manager: HostManager, files: HostFileTransfers? = nil, cover: ScreenCoverController? = nil,
         defaults: UserDefaults = .standard) {
        self.manager = manager
        let (files, cover) = (files ?? .shared, cover ?? HostFeatures.screenCover)
        (self.files, self.cover) = (files, cover)
        self.defaults = defaults
        log = SharingLog(saved: defaults.data(forKey: LastSharing.key))
        for change in [manager.objectWillChange, manager.companion.objectWillChange,
                       manager.sharedText.objectWillChange, manager.virtualDisplay.objectWillChange,
                       files.inbox.objectWillChange, files.fetch.objectWillChange, files.jobs.objectWillChange,
                       cover.objectWillChange] {
            change.sink { [weak self] _ in self?.refreshSoon() }.store(in: &subscriptions)
        }
        // A crash or a quit can leave items nobody has confirmed.
        if !log.unchecked.isEmpty { check() }
    }

    /// objectWillChange comes before the change, so read on the next turn.
    private func refreshSoon() {
        guard !refreshing else { return }
        refreshing = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    private func refresh() {
        refreshing = false
        let companion = manager.companion
        let next = SharingState(
            streaming: manager.isRunning, stopping: !manager.isRunning && !manager.engineStopped,
            viewers: manager.viewers.count, attached: companion.connected,
            listening: companion.status.listening, quiet: companion.status.quiet,
            microphone: companion.status.microphone, defaultInput: companion.status.defaultInput,
            clipboard: manager.sharedText.sharing, display: manager.virtualDisplay.isAdaptive,
            cover: cover.covered > 0, fileToMac: files.inbox.receiving != nil,
            fileFromMac: files.fetch.sending != nil, job: files.jobs.job != nil)
        if next != state { state = next }
        if next.stopping { ask(.screen) }
        stops.settle(next)
        if log.observe(next) {
            checking?.cancel()
            save()
        }
    }

    // MARK: - Stops

    func stop(_ item: SharingItem) {
        ask(item)
        switch item {
        case .screen: manager.isRunning = false
        case .audio: manager.companion.stopAudio()
        case .microphone: manager.companion.stopPhoneMicrophone()
        case .clipboard: manager.sharedText.setSharing(false)
        case .display: manager.companion.removeTemporaryDisplay()
        // Someone at the Mac wants the screens, as with "Restore screens".
        case .cover: cover.restore(.local)
        case .fileToMac: files.inbox.stopTransfer()
        case .fileFromMac: files.fetch.stopTransfer()
        case .job: files.jobs.end()
        }
        refreshSoon()
    }

    private func ask(_ item: SharingItem) {
        guard stops.phase(item) == .none else { return }
        stops.ask(item)
        // Look again once patience runs out, so the row can say it failed.
        Task { [weak self] in
            try? await Task.sleep(for: SharingStops.patience + .milliseconds(50))
            self?.objectWillChange.send()
        }
    }

    // MARK: - Last session

    /// Called after everything was told to stop.
    func finish() {
        guard log.finish(at: Date()) else { return }
        check()
    }

    /// No engine is left, and none has replaced it yet. The checks below can miss
    /// this moment after a quick off and on, and then blame the new engine.
    /// A settings restart passes through here too, but its session goes on.
    func engineEnded() {
        guard log.isOver, manager.engineStopped, !log.unchecked.isEmpty else { return }
        log.check(final: false, confirm)
        save()
    }

    func clear() {
        checking?.cancel()
        log.clear()
        save()
    }

    /// Real state can lag: the engine needs a moment to exit and Core Audio to
    /// switch the input back.
    private func check() {
        checking?.cancel()
        log.check(final: false, confirm)
        save()
        checking = Task { [weak self] in
            for attempt in 1...10 {
                guard let self, !self.log.unchecked.isEmpty else { return }
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                self.log.check(final: attempt == 10, self.confirm)
                self.save()
            }
        }
    }

    private func confirm(_ item: SharingItem) -> LastSharing.Outcome? {
        switch item {
        case .screen: return manager.engineStopped ? .normal : nil
        case .audio:
            // Only the run that muted this Mac knows it unmuted it.
            return !log.unexpected && !manager.companion.status.listening ? .normal : nil
        case .microphone:
            guard !manager.companion.status.microphone else { return nil }
            switch manager.companion.previousInputRestored {
            case true?: return .restored
            case false?: return nil
            case nil: return manager.companion.phoneIsDefaultInput ? nil : .normal
            }
        case .clipboard: return manager.sharedText.sharing ? nil : .normal
        case .display:
            return !manager.virtualDisplay.isAdaptive && !Self.temporaryDisplayExists ? .normal : nil
        case .cover: return cover.covered == 0 ? .normal : nil
        case .fileToMac: return files.inbox.receiving == nil ? .normal : nil
        case .fileFromMac: return files.fetch.sending == nil ? .normal : nil
        // The job may go on for the next session. This one can't reach it any more.
        case .job: return files.jobs.job == nil || !manager.companion.connected ? .normal : nil
        }
    }

    private static var temporaryDisplayExists: Bool {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(32, &ids, &count) == .success else { return true }
        return ids.prefix(Int(count)).contains(where: VirtualDisplay.isTemporary)
    }

    private func save() {
        if let data = log.data { defaults.set(data, forKey: LastSharing.key) }
        else { defaults.removeObject(forKey: LastSharing.key) }
    }
}
