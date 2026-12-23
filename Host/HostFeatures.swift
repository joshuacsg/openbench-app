/// The optional capabilities this Mac offers a paired viewer. Add one line per
/// feature. Each lives in its own file and owns its payload types.
@MainActor
enum HostFeatures {
    static let screenCover = ScreenCoverController(system: MacScreenCovers())
    static let microphoneSetup = MicrophoneSetup()

    static func install(on companion: HostCompanion, manager: HostManager) {
        companion.register(HostViewOnly(engine: manager.engine, companion: companion))
        companion.register(ScreenCoverFeature(cover: screenCover, companion: companion, manager: manager))
        companion.register(MicrophoneSetupFeature(setup: microphoneSetup) { [weak companion] in
            companion?.setMicrophoneAvailable($0)
        })
        let audioStop = AudioStopFeature()
        companion.register(audioStop)
        companion.onAudioStop = { audioStop.report(MacAudioStop($0)) }
        companion.onStoppedHere = { audioStop.stoppedHere($0) }
        let commands = MacCommands()
        companion.register(FocusDisplayFeature { commands.focusedDisplay() })
        companion.register(HostPower())
        companion.register(KeyboardLayoutSource())
        companion.register(HostSharingDeadline(period: manager.period))
        companion.register(InputLeaseHost())
        companion.register(ReviewedInputFeature.live())
        companion.register(StreamPriorityFeature())
        companion.register(ClipboardUndo(board: ClipboardBoard(.general)))
        RemoteCheckWindow.shared.install(on: companion, manager: manager)
        companion.register(HostDragCancel())
        companion.register(MenuSearch())
        companion.register(TextSelection())
        companion.register(NearbyControls())
        HostFileTransfers.shared.install(on: companion)
        let power = HostPowerActions(runner: PowerRunner(system: MacPowerSystem()))
        power.follow(pairing: companion.$enabled)
        power.runner.beforeLock = { screenCover.restore(nil) }
        power.runner.beforeSleep = { [weak companion, weak manager] in
            companion?.stopAudio()
            companion?.stopPhoneMicrophone()
            manager?.sharedText.setSharing(false)
            screenCover.restore(nil)
            companion?.removeTemporaryDisplay()
        }
        companion.register(power)
        companion.register(HostHandoff(companion: companion))
    }
}
