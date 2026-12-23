// OpenBenchApp.swift — iOS/iPadOS entry point.

import SwiftUI
import UIKit
import LocalAuthentication

@main
struct OpenBenchApp: App {
    @UIApplicationDelegateAdaptor(FastPortAppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            ProtectedViewer()
        }
    }
}

/// Claims external monitors: starts ExternalDisplaySceneMonitor, and
/// hands a connecting non-interactive external-display session
/// ExternalDisplaySceneDelegate when UIKit asks. Every other role keeps
/// SwiftUI's default configuration.
final class FastPortAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // Attaches our window to external-display scenes via UIScene
        // notifications (see ExternalDisplayScene.swift for why).
        ExternalDisplaySceneMonitor.shared.start()
        // Before any screen can save a Mac.
        ToolbarMode.resolve()
        // Every session, including the external monitor's, finds its key here.
        ViewerAuth.pairedKey = { ViewerPairings.saved.proofKey(CompanionKey.viewerAccount(address: $0)) }
        ViewerAuth.pairedKeys = { ViewerPairings.saved.proofKeys() }
        ViewerAuth.foundMac = { ViewerPairings.saved.learn($1, at: CompanionKey.viewerAccount(address: $0)) }
        // Opening the store deletes a remembered view that has expired.
        _ = ViewReferenceStore.shared
        return true
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        if connectingSceneSession.role == .windowExternalDisplayNonInteractive {
            let config = UISceneConfiguration(name: "External Display", sessionRole: connectingSceneSession.role)
            config.delegateClass = ExternalDisplaySceneDelegate.self
            return config
        }
        // A fresh config with no delegateClass lets SwiftUI install its
        // own scene delegate. (Returning `connectingSceneSession
        // .configuration` hands SwiftUI its own delegate class back, and
        // it then wraps itself → infinite responds(to:) recursion.)
        return UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
    }
}

/// Keep authentication local to each window. Removing the viewer also
/// disconnects its external display and cancels retries when locking.
@MainActor
final class ViewerPrivacy: ObservableObject {
    static let key = "viewer.requireAuthentication"
    @Published private(set) var unlocked = false
    @Published private(set) var checking = false
    @Published var error: String?
    private var context: LAContext?

    func lock() {
        context?.invalidate()
        context = nil
        checking = false
        unlocked = false
        error = nil
    }

    func authenticate(setting: Bool? = nil) async {
        guard !checking else { return }
        let auth = LAContext()
        context = auth
        checking = true
        error = nil
        defer {
            if context === auth { checking = false; context = nil }
        }
        let reason = setting == nil
            ? String(localized: "Unlock your remote desktops.")
            : String(localized: "Confirm the change to viewer protection.")
        do {
            guard try await auth.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason),
                  context === auth else { return }
            unlocked = true
            if let setting {
                UserDefaults.standard.set(setting, forKey: Self.key)
                SavedHostShortcuts.updateAppShortcutParameters()
                if setting { MacBattery.shared.clear() }
            }
        } catch {
            guard context === auth else { return }
            if let code = (error as? LAError)?.code, [.userCancel, .appCancel, .systemCancel].contains(code) { return }
            self.error = error.localizedDescription
        }
    }
}

private struct ProtectedViewer: View {
    @StateObject private var privacy = ViewerPrivacy()
    @AppStorage(ViewerPrivacy.key) private var required = false
    @Environment(\.scenePhase) private var phase
    @State private var attempted = false

    var body: some View {
        Group {
            if required && !privacy.unlocked {
                ContentUnavailableView {
                    Label("Viewer locked", systemImage: "lock.fill")
                } description: {
                    Text("Unlock this device to access your saved Macs.")
                } actions: {
                    Button("Unlock") {
                        Task { await privacy.authenticate() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(privacy.checking)
                }
                .task(id: phase) {
                    guard phase == .active, !attempted else { return }
                    attempted = true
                    await privacy.authenticate()
                }
            } else {
                ContentView()
                    .environmentObject(privacy)
                    .privacySensitive(required)
            }
        }
        .onChange(of: phase) { _, next in
            if next == .background {
                attempted = false
                privacy.lock()
                MacBattery.shared.left()
            }
        }
        .overlay {
            if required && phase != .active {
                ZStack {
                    Color(uiColor: .systemBackground).ignoresSafeArea()
                    Image(systemName: "lock.fill").font(.title)
                }
            }
        }
        .alert("Authentication unavailable", isPresented: Binding(get: { privacy.error != nil },
            set: { if !$0 { privacy.error = nil } })) {
            Button("OK") { privacy.error = nil }
        } message: { Text(privacy.error ?? "") }
    }
}

struct ViewerProtectionButton: View {
    @EnvironmentObject private var privacy: ViewerPrivacy
    @AppStorage(ViewerPrivacy.key) private var required = false
    @State private var confirm = false

    var body: some View {
        Button { confirm = true } label: {
            Label("Viewer protection", systemImage: required ? "lock.shield.fill" : "lock.open")
        }
        .disabled(privacy.checking)
        .confirmationDialog("Viewer protection", isPresented: $confirm, titleVisibility: .visible) {
            Button(required ? "Turn off protection" : "Require authentication") {
                Task { await privacy.authenticate(setting: !required) }
            }
            if required {
                Button("Lock now") { privacy.lock() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Use Face ID, Touch ID or your device passcode to open the viewer. With protection on, leaving the app disconnects your session. Your Mac remains signed in.")
                + Text(verbatim: "\n\n") + Text("This protects FastPort on this device. It doesn’t unlock your Mac.")
        }
    }
}
