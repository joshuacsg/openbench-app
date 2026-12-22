import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

/// Opens only from the menu. It never takes focus from the app in use.
@MainActor
final class RemoteCheckWindow: NSObject, NSWindowDelegate, RemoteCheckSurface {
    static let shared = RemoteCheckWindow()
    private var panel: NSPanel?
    private var desk: RemoteCheckDesk?
    private var closing: Task<Void, Never>?
    private var observers: Set<AnyCancellable> = []

    func install(on companion: HostCompanion, manager: HostManager) {
        let desk = RemoteCheckDesk(filter: EngineInputFilter(), enginePID: { [weak manager] in manager?.enginePID },
                                   secureInput: { IsSecureEventInputEnabled() }, readPower: PowerStatus.read)
        desk.surface = self
        self.desk = desk
        companion.register(desk)
        manager.$isRunning.removeDuplicates().sink { [weak self] running in
            if !running { self?.close() }
        }.store(in: &observers)
        companion.$enabled.removeDuplicates().sink { [weak self] enabled in
            if !enabled { self?.close() }
        }.store(in: &observers)
    }

    func open() {
        guard let desk else { return }
        if panel == nil { panel = makePanel(desk) }
        panel?.center()
        panel?.orderFrontRegardless()
        desk.windowOpened()
        closing?.cancel()
        closing = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30 * 60)) } catch { return }
            self?.close()
        }
    }

    func close() { panel?.close() }

    func windowWillClose(_ notification: Notification) {
        closing?.cancel()
        closing = nil
        panel?.contentView = nil
        panel = nil
        desk?.windowClosed()
    }

    private func makePanel(_ desk: RemoteCheckDesk) -> NSPanel {
        let panel = NSPanel(contentRect: CGRect(origin: .zero, size: RemoteCheckLayout.size),
                            styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = String(localized: "Remote check")
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        panel.becomesKeyOnlyIfNeeded = true
        // The streamed Space may not be the one the window was opened in.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.delegate = self
        panel.contentView = NSHostingView(rootView: RemoteCheckPanel(desk: desk) { [weak self] in self?.close() })
        panel.setContentSize(RemoteCheckLayout.size)
        return panel
    }

    // MARK: - RemoteCheckSurface

    private var content: CGRect? {
        guard let panel, panel.isVisible, let primary = NSScreen.screens.first else { return nil }
        return RemoteCheckLayout.flip(panel.contentRect(forFrameRect: panel.frame), primaryHeight: primary.frame.maxY)
    }

    var target: CGRect { content.map(RemoteCheckLayout.target) ?? .null }

    var targetExposed: Bool {
        guard let panel, let content, let primary = NSScreen.screens.first else { return false }
        // The corners too: a tap can miss, and it must still land on this window.
        let inner = content.insetBy(dx: 12, dy: 12)
        let points = [CGPoint(x: target.midX, y: target.midY), inner.origin, CGPoint(x: inner.maxX, y: inner.minY),
                      CGPoint(x: inner.minX, y: inner.maxY), CGPoint(x: inner.maxX, y: inner.maxY)]
        return points.allSatisfy {
            NSWindow.windowNumber(at: NSPoint(x: $0.x, y: primary.frame.maxY - $0.y),
                                  belowWindowWithWindowNumber: 0) == panel.windowNumber
        }
    }

    func place(on displayID: UInt32) -> RemoteCheckRegion? {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        guard let panel, let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[key] as? NSNumber)?.uint32Value == displayID
        }) else { return nil }
        let area = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(x: (area.midX - panel.frame.width / 2).rounded(),
                                     y: (area.midY - panel.frame.height / 2).rounded()))
        panel.orderFrontRegardless()
        return content.flatMap { RemoteCheckRegion(window: $0, display: CGDisplayBounds(displayID)) }
    }
}

private struct RemoteCheckPanel: View {
    @ObservedObject var desk: RemoteCheckDesk
    let done: () -> Void

    var body: some View {
        ZStack(alignment: .top) {
            Text("This window is only for testing. Nothing you do here opens or changes a document.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding([.horizontal, .top], 18)
            step.position(RemoteCheckLayout.targetCentre)
            Button("Done", action: done)
                .position(x: RemoteCheckLayout.size.width / 2, y: 288)
        }
        .frame(width: RemoteCheckLayout.size.width, height: RemoteCheckLayout.size.height)
    }

    @ViewBuilder private var step: some View {
        switch desk.display {
        case .waiting:
            Text("Start the check on your iPhone or iPad.").font(.title3)
        case .code(let code):
            Text(verbatim: code)
                .font(.system(size: 92, weight: .bold, design: .rounded)).monospacedDigit()
        case .target:
            Circle().fill(.tint)
                .overlay { Circle().stroke(.white, lineWidth: 5).padding(14) }
                .frame(width: RemoteCheckLayout.targetRadius * 2, height: RemoteCheckLayout.targetRadius * 2)
                .accessibilityLabel("Test target")
        case .word(let word):
            Text(verbatim: word).font(.system(size: 64, weight: .bold, design: .rounded))
        case .done(let passed):
            Label(passed ? "All steps passed" : "The check has ended",
                  systemImage: passed ? "checkmark.circle.fill" : "info.circle")
                .font(.title3)
        }
    }
}

struct RemoteCheckButton: View {
    @ObservedObject var manager: HostManager
    @ObservedObject var companion: HostCompanion

    var body: some View {
        Button("Remote check…") { RemoteCheckWindow.shared.open() }
            .disabled(!manager.isRunning || !companion.enabled)
    }
}
