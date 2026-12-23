import SwiftUI

/// Preferences belong to the named Mac, so the same machine can be
/// reached over Bonjour, a saved LAN address or its Tailscale address.
struct ViewerProfile: Equatable {
    var trackpad = false
    var dedicatedPad = false
    var dragLock = true
    var followPointer = true
    var trackingSpeed: CGFloat = 1
    var keyClicks = false
    var receiveClipboard = false
    var autoKeyboard = false
    var followViewport = true
    var displaySize = 1280
    var padHeight: CGFloat = 186
    var keysHeight: CGFloat = 244
    var autoResize = false
    var startAdaptive = false
    var pointToDialogs = true
    var matchMacLayout = true
    var correctDrafts = false
    var capitalizeDrafts = false
    var showBattery = false
    /// The iOS keyboard that opens first. nil is the one used last.
    var keyboardLanguage: String?

    /// Without a viewer shape to follow there is nothing to match automatically.
    var resizesItself: Bool { autoResize && followViewport }
    var toolbar = ToolbarLayout()
    var oneHand = OneHandPreferences()

    static func key(for host: FluxHost) -> String {
        let name = host.name.isEmpty ? host.id : host.name
        return "viewer.profile.v1.\(host.pixelPort).\(name)"
    }

    static func load(_ key: String, defaults: UserDefaults = .standard) -> Self {
        var profile = ViewerProfile()
        let values = defaults.dictionary(forKey: key) ?? [:]
        profile.trackpad = values["trackpad"] as? Bool ?? defaults.bool(forKey: "input.trackpadMode")
        profile.dedicatedPad = values["dedicatedPad"] as? Bool ?? false
        profile.dragLock = values["dragLock"] as? Bool ?? true
        profile.followPointer = values["followPointer"] as? Bool ?? true
        profile.keyClicks = values["keyClicks"] as? Bool ?? false
        profile.receiveClipboard = values["receiveClipboard"] as? Bool ?? false
        profile.autoKeyboard = values["autoKeyboard"] as? Bool ?? false
        profile.followViewport = values["followViewport"] as? Bool ?? true
        if let edge = values["displaySize"] as? Int, AdaptiveRequest.sizes.contains(edge) {
            profile.displaySize = edge
        }
        func number(_ key: String, fallback: CGFloat, limits: ClosedRange<CGFloat>) -> CGFloat {
            guard let n = values[key] as? NSNumber, n.doubleValue.isFinite else { return fallback }
            return min(limits.upperBound, max(limits.lowerBound, CGFloat(n.doubleValue)))
        }
        profile.trackingSpeed = number("trackingSpeed", fallback: 1, limits: 0.25...4)
        profile.padHeight = number("padHeight", fallback: 186, limits: 90...500)
        profile.keysHeight = number("keysHeight", fallback: 244, limits: 165...420)
        profile.autoResize = values["autoResize"] as? Bool ?? false
        profile.startAdaptive = values["startAdaptive"] as? Bool ?? false
        profile.pointToDialogs = values["pointToDialogs"] as? Bool ?? true
        profile.matchMacLayout = values["matchMacLayout"] as? Bool ?? true
        profile.correctDrafts = values["correctDrafts"] as? Bool ?? false
        profile.capitalizeDrafts = values["capitalizeDrafts"] as? Bool ?? false
        profile.showBattery = values["showBattery"] as? Bool ?? false
        if let language = values["keyboardLanguage"] as? String, (1...40).contains(language.utf8.count) {
            profile.keyboardLanguage = language
        }
        profile.toolbar = ToolbarLayout(shown: values["toolbarShown"], hidden: values["toolbarHidden"])
        profile.oneHand = OneHandPreferences(values["oneHand"] as? [String: Any] ?? [:])
        return profile
    }

    func save(_ key: String, defaults: UserDefaults = .standard) {
        var values = ["trackpad": trackpad, "dedicatedPad": dedicatedPad, "dragLock": dragLock,
                      "followPointer": followPointer, "trackingSpeed": Double(trackingSpeed),
                      "keyClicks": keyClicks, "receiveClipboard": receiveClipboard,
                      "autoKeyboard": autoKeyboard, "padHeight": Double(padHeight),
                      "followViewport": followViewport, "displaySize": displaySize,
                      "keysHeight": Double(keysHeight),
                      "autoResize": autoResize, "startAdaptive": startAdaptive,
                      "pointToDialogs": pointToDialogs, "oneHand": oneHand.saved,
                      "matchMacLayout": matchMacLayout, "correctDrafts": correctDrafts,
                      "capitalizeDrafts": capitalizeDrafts, "showBattery": showBattery] as [String: Any]
        values["keyboardLanguage"] = keyboardLanguage
        // An untouched toolbar follows later changes to the default order.
        if toolbar != ToolbarLayout() {
            values["toolbarShown"] = toolbar.saved.shown
            values["toolbarHidden"] = toolbar.saved.hidden
        }
        defaults.set(values, forKey: key)
    }
}

enum ThumbEdge: String { case off, left, right }

/// Everything here is off until it is chosen. Unknown or damaged values load
/// as off, so an older or newer profile never adds a control by itself.
struct OneHandPreferences: Equatable {
    var thumbEdge = ThumbEdge.off
    var nudge = false
    var cancelDrags = false
    var spotlightTap = false

    init() {}

    init(_ values: [String: Any]) {
        thumbEdge = (values["thumbEdge"] as? String).flatMap(ThumbEdge.init) ?? .off
        nudge = values["nudge"] as? Bool ?? false
        cancelDrags = values["cancelDrags"] as? Bool ?? false
        spotlightTap = values["spotlightTap"] as? Bool ?? false
    }

    var saved: [String: Any] {
        ["thumbEdge": thumbEdge.rawValue, "nudge": nudge, "cancelDrags": cancelDrags, "spotlightTap": spotlightTap]
    }
}

#if os(iOS)
struct ViewerPreferences: View {
    let hostName: String
    @Binding var profile: ViewerProfile
    @Binding var watchPreviewEnabled: Bool
    var assist: InputAssist?
    @ObservedObject var macLayout: ViewerKeyboardLayout
    /// Whether this Mac can report its battery. nil if the widget can't show it.
    var battery: Bool?
    @AppStorage("watch.controls") private var watchEnabled = false
    @AppStorage(ToolbarMode.key) private var toolbarMode = ToolbarMode.all
    @Environment(\.dismiss) private var dismiss
    @State private var confirmReset = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Screen as trackpad", isOn: $profile.trackpad)
                    Toggle("Separate trackpad", isOn: $profile.dedicatedPad)
                    Toggle("Follow pointer when zoomed", isOn: $profile.followPointer)
                    Toggle("Hold to lock a drag", isOn: $profile.dragLock)
                } header: {
                    Text("Pointer")
                } footer: {
                    Text("Hold still on the trackpad until the lock appears. Lift and slide as many times as needed, then tap to drop.")
                }
                OneHandSettings(preferences: $profile.oneHand,
                                trackpadSurface: profile.trackpad || profile.dedicatedPad, assist: assist)
                Section {
                    LabeledContent("Tracking speed") {
                        Text(profile.trackingSpeed, format: .percent.precision(.fractionLength(0)))
                            .foregroundStyle(.secondary).monospacedDigit()
                    }
                    Slider(value: $profile.trackingSpeed, in: 0.25...4, step: 0.05) {
                        Text("Tracking speed")
                    } minimumValueLabel: { Image(systemName: "tortoise") }
                      maximumValueLabel: { Image(systemName: "hare") }
                    .accessibilityValue(Text(profile.trackingSpeed, format: .percent.precision(.fractionLength(0))))
                    Button("Use standard speed") { profile.trackingSpeed = 1 }
                        .disabled(profile.trackingSpeed == 1)
                }
                Section {
                    Toggle("Key clicks", isOn: $profile.keyClicks)
                    Toggle("Receive copied text from Mac", isOn: $profile.receiveClipboard)
                    TypingPreferences(profile: $profile, macLayout: macLayout)
                } header: {
                    Text("Keyboard and clipboard")
                } footer: {
                    TypingPreferencesNote(macLayout: macLayout)
                }
                Section {
                    Toggle("Allow Apple Watch controls", isOn: $watchEnabled)
                    if watchEnabled {
                        Toggle("Allow Watch snapshots", isOn: $watchPreviewEnabled)
                    }
                } header: {
                    Text("Apple Watch")
                } footer: {
                    Text("Tap Look on your Watch for one snapshot of this display. Permission ends when you leave the app, change displays or disconnect.")
                }
                if let battery { MacBatterySection(offered: battery, on: $profile.showBattery) }
                Section {
                    Picker("Toolbar", selection: Binding(
                        get: { toolbarMode == .essential ? .essential : .all },
                        set: { toolbarMode = $0 }
                    )) {
                        Text("Essential").tag(ToolbarMode.essential)
                        Text("All controls").tag(ToolbarMode.all)
                    }
                    if toolbarMode != .essential {
                        NavigationLink("Customize toolbar") { ToolbarEditor(layout: $profile.toolbar) }
                    }
                } footer: {
                    Text("Essential shows Keyboard, Send, More and Close on every Mac. A customized toolbar is saved for this Mac.")
                }
                Section {
                    Button("Reset controls", role: .destructive) { confirmReset = true }
                        .confirmationDialog("Reset controls for this Mac?", isPresented: $confirmReset, titleVisibility: .visible) {
                            Button("Reset", role: .destructive) {
                                profile = ViewerProfile()
                                watchPreviewEnabled = false
                            }
                        } message: {
                            Text("This also restores the toolbar.")
                        }
                } footer: {
                    Text("These preferences apply to \(hostName) on this device.")
                }
            }
            .navigationTitle("Controls")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}
#endif
