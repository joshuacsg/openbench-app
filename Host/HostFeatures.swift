/// The optional capabilities this Mac offers a paired viewer. Add one line per
/// feature. Each lives in its own file and owns its payload types.
@MainActor
enum HostFeatures {
    static let screenCover = ScreenCoverController(system: MacScreenCovers())
    static let microphoneSetup = MicrophoneSetup()

    static func install(on companion: HostCompanion, manager: HostManager) {
        companion.register(ScreenCoverFeature(cover: screenCover, companion: companion, manager: manager))
        companion.register(MicrophoneSetupFeature(setup: microphoneSetup) { [weak companion] in
            companion?.setMicrophoneAvailable($0)
        })
    }
}
