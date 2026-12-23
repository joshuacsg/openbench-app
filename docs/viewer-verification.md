# Viewer verification

This record covers the [Nimvo-inspired work](nimvo-reference.md) in both Apple projects. The [viewer guide](viewer-guide.md) shows how to reach the controls. The goal of these checks is to distinguish a compiled feature, an exercised protocol and a verified device experience.

## Reproduce the local checks

Run from the repository root on a Mac with Xcode selected. The 16 December 2026 checks used arm64, Xcode 26.6, iOS 26.5 and watchOS 26.5 simulators.

```sh
Scripts/test-offline.sh
Scripts/test-builds.sh Debug
Scripts/test-builds.sh Release
```

- The offline runner uses temporary outputs. With a local `flux-host` binary it covers 25 groups. Its last group uses an ephemeral loopback echo server. Set `FLUX_HOST` to the executable if it is outside the default development path. The runner prints a skip if unavailable.
- The build script starts with clean DerivedData and compiles iOS, Mac Host and Mac Viewer in both projects. Debug targets simulators and macOS. Release targets generic devices and macOS. Neither signs, archives or distributes an app.
- Each project checks the embedded Watch app and widget, matching bundle versions, iPhone and iPad alternate icons, App Intents metadata and compiled permission tables. The [catalog checks](../Localizations/README.md) cover 519 extracted keys within 555 interface strings, five iOS permission strings, four Mac host descriptions and three Siri phrases across nine languages. Native-language review remains necessary.

## Verification record

| Area | Evidence and result |
| --- | --- |
| Build and packaging | Both projects passed unsigned Debug and Release builds for each of the three main schemes. The two embedded products were checked in each iOS app. |
| Input and layout | 75 trackpad checks, 96 keyboard/trackpad layout cases, 640 minimap drag bounds, touch and drag state checks, shortcut validation, profile persistence, saved aliases and manual address parsing passed. |
| Streaming | Reassembly tests cover 135 single-fragment loss cases. A synthetic HEVC keyframe and delta frame passed through reassembly and VideoToolbox. Snapshot delivery uses a fresh frame and cancels on disconnect. The local echo check matched QUIC certificate metadata to the process’s public certificate. |
| Recovery | Retrying, timeout, interruption, stale callbacks, display state invalidation, late input, attachment cancellation and background teardown passed. Testing the trust prompt’s lifecycle does not enable host authentication. |
| Companion | TLS loopback exercised ordering, pairing, one active viewer, stream replacement, restart expiry, menu context, clipboard transfer, temporary display requests and media teardown. System integration points were substituted to avoid capturing the real desktop or changing a Mac setting. |
| Audio and microphone | Offline resampling and waveform checks passed. Driver tests used a temporary bundle and synthetic samples, including sanitizer checks for buffering, clock, ownership and restoration. No HAL driver was installed. |
| Phone and tablet | Confirmed the saved-host path, first-use practice, keyboard and trackpad together, sticky modifiers, icon change, translated screens and large text in isolated simulators. See the [actual screens](viewer-guide.md). |
| Apple Watch | A paired simulator received connection status, sent Next slide to the test phone, displayed a fresh chart from the phone and cleared the snapshot after five seconds. Repeating Look returned a new snapshot. |

## Interactive loopback pass

The screenshots came from an isolated phone, tablet and paired Watch. A temporary QUIC sender streamed a generated 640 × 360 HEVC test chart at 12 fps on loopback. That cadence was chosen for the test and says nothing about live capture throughput or latency. The interactive sender was a local test fixture. It is outside the bundled apps and the repeatable offline runner.

1. Connect to the chart, show both input surfaces and select 300% zoom. The minimap followed the viewport without covering the pad. Fit returned to 100%.
2. Replace the chart with a peer that answers control messages without sending a picture. The viewer covered the old desktop, removed inaccessible stream actions from the accessibility tree and offered Close followed by Retry. On reconnect, the viewer restored display selection. Command-C reached the synthetic receiver as four key events.
3. Select only a generated screenshot through Photos. Verify size, destination and thumbnail before sending. Stop leaves the item in the tray with a warning that it may have arrived. Retry delivered the expected PNG bytes and cleared the tray.
4. Delay reading a separate synthetic 12 MiB payload. Disconnect during transfer. The receiver observed a stream reset. A separate cancel and retry returned one failure and one success. No macOS pasteboard was involved.
5. Request a Watch preview, switch away or let it expire, then request again with permission. Verify a single fresh frame, timing and dismissal. The Watch app never received a live video feed.
6. Rotate the phone with both the keyboard and pad enabled. Hide the toolbar. The floating ellipsis stayed on the video pane, the O and P keys each delivered one text event to the receiver, and reopening the toolbar preserved the layout.

## Small-screen input checks on 23 December 2026

The input test app ran on a disposable iPhone SE (3rd generation) simulator at 375 pt wide. It used synthetic touches, a generated desktop and fixed keyboard reports. After a minimap overlap was fixed, all 95 checks passed. The simulator was removed after the run.

<p>
  <img src="viewer/azerty.png" alt="French AZERTY keys with the keyboard layout named on the space bar" width="180">
  <img src="viewer/qwertz.png" alt="German QWERTZ keys with the umlauts visible" width="180">
  <img src="viewer/minimap-short-right.png" alt="Minimap above the nudge pad beside a thumb strip, with trackpad and keys open" width="180">
</p>

<p>
  <img src="viewer/typing.png" alt="Typing preferences keep a saved German keyboard and explain that it is unavailable" width="180">
  <img src="viewer/review.png" alt="The offline review sheet displays a bilingual draft and English and French language choices" width="180">
</p>

Use `Scripts/test-input-surface.sh` for the input checks. The script's `show` mode accepts `azerty`, `qwertz`, `minimap-short-right`, `typing` and `review` for these views. No speech was recorded, keyboard settings changed or text sent to a Mac.

## Physical device acceptance

Run these on devices you control with a signed viewer and host before distribution. They exercise behavior the offline and simulator runs cannot prove.

- **Connection and identity.** Pair while Stream is off. Test camera scan and manual entry, saved Keychain state after relaunch, alternate LAN and VPN addresses, revocation and re-pairing. Confirm that revocation ends paired services. Review base QUIC peer authentication separately before wider deployment.
- **Desktop and permissions.** Exercise real Screen Recording, Accessibility and system audio permissions, including denial. Try two physical displays and a persistent virtual one. Turn on the adaptive display, rotate, resize the input surfaces and move a test window. Disconnect, interrupt the network and quit the host. Confirm temporary display removal, persistent display survival and window placement.
- **Input.** In a disposable document, verify direct selection, precision clicking, rapid mode changes, inertial scroll interruption, held drag and drop, cancellation, and physical mouse speed. At 6× zoom, hit each corner, tap Fit and switch monitors. Check a hardware keyboard, international composition, Pencil pressure, tilt and hover, plus the iPad’s external display routes.
- **Commands and privacy.** Test a supported Mac app, a secure field and a changed foreground window. Check shortcut order, text focus and the correct target. Verify denied clipboard consent, sensitive clipboard markers, copying in each direction, speech recognition availability and camera/video transfer. Test an interrupted transfer before sending again.
- **Media.** Listen with and without Quiet on Mac. Check the host and viewer indicators, interruption and restoration after a call. On an approved test Mac with the signed [virtual microphone](../Microphone/README.md), select a temporary default input, then manually choose another input and verify it survives disconnect.
- **System features.** Test Face ID, Touch ID and passcode cancellation, cold launches from Siri, Shortcuts, placed widgets and Control Center. Check renamed and deleted hosts. Try a physical Watch with controls off, preview consent on, multiple viewer windows and an interrupted connection.
- **Accessibility and language.** Check VoiceOver focus and announcements, larger text, reduced motion, both appearances, localized phrases and permission dialogs with native speakers.

Release, notarization, device provisioning and driver installation are independent of a successful build.
