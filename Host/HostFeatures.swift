/// The optional capabilities this Mac offers a paired viewer. Add one line per
/// feature. Each lives in its own file and owns its payload types.
@MainActor
enum HostFeatures {
    static func install(on companion: HostCompanion, manager: HostManager) {
        let audioStop = AudioStopFeature()
        companion.register(audioStop)
        companion.onAudioStop = { audioStop.report(MacAudioStop($0)) }
        let commands = MacCommands()
        companion.register(FocusDisplayFeature { commands.focusedDisplay() })
        companion.register(MenuSearch())
        companion.register(TextSelection())
        companion.register(NearbyControls())
    }
}
