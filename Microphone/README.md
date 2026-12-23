# FastPort Microphone

Optional macOS 14+ CoreAudio HAL plug-in. It publishes one input named **FastPort Microphone**. The input is silent until an authorized host feeds it. As with any system input, other apps with microphone access can listen when it is enabled. There is no capture, network service, recording, or audio file.

## Host integration

Both macOS host targets compile `Host/MicrophoneOutput.swift`. The driver is built separately. No driver artifact is needed to build or run the app.

Keep one `MicrophoneOutput()` on the main actor. In the app that is `HostCompanion.output`, and **Test driver** uses the same one, because `probe()` steps aside only for a session of its own instance. Check `isInstalled` for availability, then call `try output.start(useAsDefault: false)` on explicit enable. Pass `true` only for a separate user choice to change the Mac's default input. Feed `output.push(pcm)` in order at capture cadence (raw mono 24 kHz signed little-endian Int16, 1–2,400 samples per call). Call `output.stop()` on disable, disconnect, and before quitting. Use `onDeviceLost` to turn off the UI and upstream sender. A lost session requires a new start.

Stop restores the prior input by UID only if FastPort is still selected and the original device is available. Restoration is best effort. After a crash, reselect the original input manually if needed.

## Build and offline test

From the repository root with Xcode and its macOS SDK installed, run each script independently.

```sh
Microphone/test.sh
Microphone/test-package.sh
Microphone/build.sh
```

Tests build in a unique temporary directory, load that bundle directly with a stub host, check unauthorized access, exercise the audio queue with synthetic samples under ASan/UBSan, and use a fake HAL for Swift. They never register the driver or change audio settings. A real signed host and installed HAL are needed to verify macOS property forwarding and sender identity.

The build creates a universal `Microphone/build/FastPortMicrophone.driver`. Supply a fresh absolute directory as the first argument for subsequent builds. Sign the finished bundle before installation. For distribution, use your Developer ID Application identity and notarize the distribution package.

```sh
driver=Microphone/build/FastPortMicrophone.driver
codesign --force --options runtime --timestamp --sign "Developer ID Application: YOUR NAME (TEAMID)" "$driver"
codesign --verify --strict --verbose=2 "$driver"
```

The **host app** must be Apple Development or Developer ID signed as `com.joshiee.fastport.host` by team `6T4Q524WV2`. Ad hoc hosts are rejected. If changing identities, update the requirement in `Driver.c` and rebuild. A missing client PID or failed signature check denies the session.

## Package

`Microphone/package.sh FRESH_OUTPUT_FOLDER` builds the driver and writes `FastPortMicrophone-<version>.pkg` there. It installs nothing. The package holds only the driver, owned by root:wheel, for `/Library/Audio/Plug-Ins/HAL`. It has no scripts and asks for a restart at the end. Set `DRIVER_IDENTITY` and `INSTALLER_IDENTITY` to sign it. `Scripts/build-host-dmg.sh --with-microphone` signs, notarizes and embeds it in the app. The host opens a package only when team `6T4Q524WV2` signed it, so an unsigned one is for inspection. `Microphone/test-package.sh` checks the contents without the installer.

**Phone microphone…** in the host menu shows what is installed, tests the driver on request and points here when a build has no package.

## Manual installation and removal

1. Quit the host. In Finder use **Go → Go to Folder** and open `/Library/Audio/Plug-Ins/HAL/`. Copy the signed `FastPortMicrophone.driver` there with administrator approval. Keep it administrator-owned and protected against modification by ordinary users. Restart the Mac. See [Apple's HAL sample](https://developer.apple.com/documentation/coreaudio/creating-an-audio-server-driver-plug-in).
2. Verify the single input in Audio MIDI Setup. Select it explicitly in a receiving app. With default switching off, verify silence, enable forwarding, check the input meter, then disable and confirm silence. Separately test opt-in restoration and changing the selection manually during a session.
3. To remove, disable forwarding, quit the host, select another input if necessary, move only `FastPortMicrophone.driver` out of that HAL folder and restart.

## Transport

The global-scope device property `fpM1` carries a CFData property list. Each write contains a command byte (1 open, 2 audio, 3 close, 4 keepalive), a fresh per-session 16-byte UUID and, for audio only, PCM. Reads return a constant boolean. The driver binds one writer to the HAL client PID and token. A 750 ms heartbeat maintains a three-second lease. The 200 ms FIFO drops oldest samples on overflow, flushes stale data after a 250 ms gap, and returns silence on underrun or contention. No audio is queued without a reader.
