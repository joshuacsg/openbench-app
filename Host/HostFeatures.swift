/// The optional capabilities this Mac offers a paired viewer. Add one line per
/// feature. Each lives in its own file and owns its payload types.
@MainActor
enum HostFeatures {
    static func install(on companion: HostCompanion, manager: HostManager) {
        companion.register(HostViewOnly(engine: manager.engine, companion: companion))
        let audioStop = AudioStopFeature()
        companion.register(audioStop)
        companion.onAudioStop = { audioStop.report(MacAudioStop($0)) }
        companion.onStoppedHere = { audioStop.stoppedHere($0) }
        let commands = MacCommands()
        companion.register(FocusDisplayFeature { commands.focusedDisplay() })
        companion.register(HostPower())
        companion.register(HostSharingDeadline(period: manager.period))
        companion.register(InputLeaseHost())
        companion.register(ReviewedInputFeature.live(companion))
        let undo = ClipboardUndo(board: ClipboardBoard(.general))
        undo.clear(whenRevoked: companion.$enabled)
        companion.register(undo)
        RemoteCheckWindow.shared.install(on: companion, manager: manager)
        companion.register(HostDragCancel())
        let power = HostPowerActions(runner: PowerRunner(system: MacPowerSystem()))
        power.follow(pairing: companion.$enabled)
        power.runner.beforeSleep = { [weak companion, weak manager] in
            companion?.stopAudio()
            companion?.stopPhoneMicrophone()
            manager?.sharedText.setSharing(false)
            companion?.removeTemporaryDisplay()
        }
        companion.register(power)
    }
}
