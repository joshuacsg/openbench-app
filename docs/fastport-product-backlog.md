# FastPort product backlog

**Planning review · 22 December 2026 · Build 29**

FastPort should let someone leave a Mac running, check it from a phone and act with confidence that the picture and target are current. Can the owner complete a harmless task over the network they will actually use, then tell when it is safe to act again after a disruption?

| Scope | Count | How to read it |
| --- | ---: | --- |
| [Original Nimvo comparison](nimvo-reference.md) | 65 | 43 covered, 12 partial and 10 missing in the build 29 review. Coverage measures available actions. Physical verification is tracked separately. |
| [Open comparison items](#open-comparison-items) | 22 | The 10 missing and 12 partial checks above, including deliberate exclusions. |
| [New proposals](#new-proposals) | 29 | Seven independent Claude Opus 5.6 reviews returned five ideas each. Five groups overlapped. Each of the 35 suggestions maps to one entry below. |
| Total items for consideration | 51 | 22 existing gaps plus 29 new proposals. New ideas do not change the original denominator. |

## What to test first

1. **Run a remote check before leaving (F03).** A dated result for a real VPN connection, picture, tap and sample word would answer the question the local practice screen cannot. It would also give the rest of the trials a safe target.
2. **Pause input on a stale picture (F01).** Block video while control traffic continues. Compare that failure with a healthy Mac displaying a completely still document. A timer based on motion alone would misclassify the second case.
3. **Check the destination before submitting (F02).** Change the focused window while someone drafts a reply. Keep the draft intact and require a deliberate choice if the intended destination is gone.

### Existing work that stays ahead of wider rollout

- **Verify the Mac on every channel (B20) and enforce view-only mode on the Mac (B07).** Pairing currently protects companion features. Require the same verified host identity when a device changes network routes. Treat remote login (B09) as a separate decision.
- **Fix inaccurate host status.** In one 58-second session, the video connection closed but the menu kept reporting a connected client. [The parser](../Host/HostManager.swift#L357-L381) handles a send failure but misses this connection-close message. Check connect, disconnect and reconnect, including a second viewer. Also test quoted bitrate values against the host’s parser.
- **Measure actual motion.** The sample sent 867 frames at 1920 × 1240 over a private VPN. The desktop barely changed after the 120 fps request. That sample cannot establish a throughput ceiling or end-to-end latency. Compare the same rotating chart and scrolling text at 30, 60 and 120 fps on LAN and VPN. Record the screen refresh limit, displayed frame intervals, input-to-visible response, loss and recovery. Include a still image as a control.
- **Complete the [device checklist](viewer-verification.md#physical-device-acceptance).** Test actual permissions, monitors, audio routes, assistive technologies, accessories and interruptions. Build 29 includes the viewer and a development-signed Mac host. Its optional microphone driver is a separate install.

## New proposals

The [three P0 trials](#p0-trials-3), [12 P1 improvements](#p1-improvements-12) and [14 P2 experiments](#p2-experiments-14) extend the [ten existing workflows](nimvo-reference.md#what-openbench-implements). The order reflects the consequences of a mistake, likely frequency of use and which other work it enables. Each unchecked box describes a proposed test. These trials have not run yet.

Effort estimates are relative. **S** is a local change, **M** coordinates several behaviors or needs a new signal, and **L** changes access permissions, data movement or device architecture.

### P0 trials (3)

Test these three failure modes before expanding what can be controlled remotely.

#### F01 · Pause input when the picture freezes

A tap on a stalled picture could land on a dialog that appeared after the last visible frame. Dim the picture and show “Picture paused. Input stopped.” Release held buttons and modifiers, discard new input and ask the user to resume once a current frame appears.

- [ ] Pause video while control replies continue, then interrupt both during a drag. Across 20 trials, mark each stall within one second and release held input within two seconds. No new input during the hold should reach the Mac, even after recovery. Leave a healthy static desktop alone for 30 minutes with zero false holds.
- Compare the host’s latest picture with the last one actually presented. A still screen, a stalled capture and a paused external display need distinct signals. Never allow a blind click-through.
- **Effort M** · Streaming, Session safety

#### F02 · Check the destination before typing

A user drafts a reply while a different app steals focus. Bind a reviewed draft to its original app and window. If the Mac can no longer confirm the target at send time, keep the draft on the phone and offer to review the new target.

- [ ] Switch between two test editors during 100 sends, including Type and Return. Require zero wrong-window insertions, no stray Return and an intact draft on every refusal. Include one closed window and one secure field.
- Verify at the Mac immediately before acting. A window ID alone cannot distinguish tabs or fields. Explain the verified scope and fail safely when the target is unknown.
- **Effort M** · Professional work

#### F03 · Run a remote check before leaving

Before walking away, open a disposable Mac test window. From the phone on the intended connection, match a picture, click a target and type a sample word. Show dated results for video, input and companion, plus sleep and battery warnings.

- [ ] Separately deny capture, deny input, disconnect the test VPN and stop only the companion. Each trial should identify the correct failed step and show one repair. A LAN-only test must never mark the VPN path as passed.
- Keep the test voluntary. Never type into a real document. Consider a separate time-limited keep-awake option with battery warnings. A pass describes one path at one time.
- **Effort M** · First use, Professional work

### P1 improvements (12)

Pick one problem at a time. Start with F04 and F05 for interrupted audio, or F12 and F13 for phone-only work. F11 depends on B20.

#### F04 · Rotate without restarting the stream

Opening the keyboard can resize an adaptive desktop and cut audio. Fit the picture locally first and offer “Resize Mac to fit”. Keep automatic matching available as a preference.

- [ ] With a chart and test tone, rotate ten times and open the keyboard five times. Expect correct tap locations, uninterrupted audio and zero remote resizes until one explicit resize triggers exactly one request.
- Separate local layout from the remote desktop size. Keep the resize action reachable if letterboxing makes text small.
- **Effort S** · Displays

#### F05 · Resume listening in one tap

After a call, display change or lost audio route, explain why sound stopped. Show the current output and offer to resume with the previous Quiet on Mac choice. The microphone remains off.

- [ ] Interrupt a test tone with a call, headphone removal, display change and restart. Show the correct reason or “Unknown”, restore listening with one tap when available, and never automatically enable microphone sharing.
- Check the output route again when tapped. If it changed to speakers, prompt before playing.
- **Effort S** · Media and files

#### F06 · Find a dialog on another display

When a window opens outside the viewed monitor, offer “Show on Left Display” and a way back to the previous zoom and position. Leave the window in place.

- [ ] Randomize dialogs across three test monitors. Beat the current picker’s median find time without a wrong display hint. Going back must restore the original region.
- Use the focused display only, without window titles. Suppress rapid changes and fall back to the picker without Accessibility permission.
- **Effort M** · Displays

#### F07 · Flag an interrupted submission

If the connection drops during Type and Return, show “Delivery unknown” after reconnect. Let the person inspect the Mac or recover the draft. Never resubmit it automatically.

- [ ] Cut the link before, during and after a send to a dummy counter. Label every uncertain send clearly, with zero automatic repeats and no retained text after session end.
- Typing and file transfer have different acknowledgements. Keep at most one protected draft in memory. Avoid implying that the app accepted a command.
- **Effort S** · Professional work

#### F08 · Show what is being shared

The host shows which features are active and lets the local user stop each optional one. Afterward, show whether audio, clipboard, microphone and display settings returned to normal.

- [ ] Compare the list with scripted feature combinations and interrupted sessions. Five new testers should each be able to say exactly what is still active.
- Fix the stale connected badge first. Keep only the last summary locally, with a clear action. Omit app names and content. Distinguish unverified viewers.
- **Effort M** · Session safety

#### F09 · Set an end time for sharing

The Mac owner can choose a sharing duration or stop manually. Both screens show the end time and a warning. Only the Mac owner can extend it.

- [ ] Use a short timer while connected, while disconnected and across a host relaunch. Every expired session must stop video and companion features, with no automatic restart.
- Show expiry before the user leaves. Test clock changes and wake from sleep. Keep sharing duration separate from keeping a Mac awake.
- **Effort S** · Session safety

#### F10 · Recover from a lost phone

One Mac action stops Stream, revokes companion access and verifies both results. Explain which other devices need to pair again and what could still connect if the owner restarts Stream.

- [ ] Give six testers a fictional lost phone and two paired viewers. At least five should finish unaided and explain the limits. Both viewers must lose paired services and Stream must remain off.
- Require confirmation before revoking all devices. Companion revocation alone cannot block the current base stream. Show partial failure explicitly.
- **Effort S** · Session safety

#### F11 · Pair one Mac across networks

Let the owner approve LAN and VPN routes for one verified Mac. Try the other approved route on failure and restore the same display, zoom and controls. Leave audio and microphone off.

- [ ] Switch routes 20 times and compare with manual reconnection. A different test Mac at the old address must be refused. Restore the view without queued input or automatic microphone use.
- Requires verified host identity across all channels. Never combine hosts by name or address alone. Distinguish route failure from identity mismatch.
- **Effort L** · First use, Streaming

#### F12 · Scroll and right-click with one thumb

An optional inset strip scrolls with one thumb. A labeled secondary-click button arms just the next tap. Let users choose the left or right edge.

- [ ] With one thumb, find row 150 of 200 and open its context menu ten times in a row without an unintended primary click. Verify cancellation clears the armed state.
- Keep the strip away from system gestures. Require deliberate movement and provide a VoiceOver cue.
- **Effort M** · One-handed use

#### F13 · Nudge before clicking

Offer a four-way control that moves the cursor one Mac point at a time and a separate Click action. Put it near the thumb, outside the target area.

- [ ] Compare one-thumb accuracy on eight-point targets with today’s zoomed trackpad. Require fewer wrong clicks without making the median task more than 25% slower.
- Confirm unaccelerated movement at each display scale. Respect Reduce Motion and keep the feature off the main toolbar until requested.
- **Effort S** · One-handed use

#### F14 · Start with fewer controls

A new user sees Keyboard, Send, More and Close with a brief tap and zoom hint. More reveals all controls and the full toolbar. Preserve existing layouts.

- [ ] Have new testers open, edit and save a dummy document. Require fewer mistaken taps without lowering completion or making secondary click harder to find.
- This is a first-use default, separate from toolbar customization. Do not hide active sharing indicators, Stop or the way back.
- **Effort S** · First use

#### F15 · Prepare a readable support report

After a failure, show a short explanation of which step failed. Let the user review, remove lines and copy or share the report themselves.

- [ ] Inject four known faults and have a second person identify them from the report. Seed dummy names, addresses, filenames and typed text. None should appear in the default report.
- Use an allowlist of diagnostic fields and a shared list of failure stages. Exclude raw logs, screen contents and pairing data. Nothing leaves the device on its own.
- **Effort S** · First use

### P2 experiments (14)

These are feasibility trials. F17 follows the motion comparison. F18 and F19 require B20. F25 needs F23, F28 needs F19 and F29 needs F18.

#### F16 · Cancel a drag deliberately

During drag lock, offer Cancel drag away from the drop target. Request cancellation before releasing the pointer and say “Cancel sent. Check the Mac.”

- [ ] Over a wrong folder, cancel 30 drags of disposable Finder files. Require zero moves and zero stuck buttons. Repeat separately in each additional supported app.
- Apps handle Escape differently. Verify ordering and limit support to tested contexts. Never promise that a file move was undone.
- **Effort S** · One-handed use

#### F17 · Choose readable text or smoother motion

When bandwidth falls, let someone choose between preserving text detail and keeping motion even. Show what changed and keep Automatic as the default.

- [ ] Replay the same text scroll and moving chart on a constrained link. The text choice should reduce reading errors and the motion choice should reduce long gaps between presented frames. Compare both with Automatic.
- Measure displayed frames on real hardware before tuning. Avoid repeated quality swings. Keep the user’s explicit selection for the session.
- **Effort M** · Streaming

#### F18 · Save files with a receipt

Add Save to Mac beside Paste. Save into a Mac-approved folder and report Saved, Not saved or Unknown for each file. Check an unknown result before retrying.

- [ ] Send 20 generated files and interrupt around the last byte. Every Saved file must match its source. Expect no duplicates, overwritten originals or incomplete files with final names.
- Verify the transfer peer first. Limit access to the approved folder, never automatically open files and distinguish a saved file from an accepted paste.
- **Effort M** · Media and files

#### F19 · Bring a selected Mac file back

Select a file in Finder, review its name, type and size on the phone and confirm a read-only transfer into a preview or Files.

- [ ] Try ten generated files including an empty file, a long name and one modified during transfer. Unchanged copies must match. Reject changed or unapproved files and never start before confirmation.
- Require verified transfers, separate Mac permission and visible selection. Reject ambiguous selection changes. No general file browser or background sync.
- **Effort L** · Media and files

#### F20 · Undo a clipboard replacement

After Copy to Mac, offer a short-lived option to restore one previous plain-text item if nothing has changed since the copy.

- [ ] Restore plain text, then try again after copying something else on the Mac. Preserve the newer copy. Verify styled, concealed and transient items are skipped and the buffer clears on expiry or quit.
- Opt in on the Mac. Keep one item there in memory for at most two minutes, never send it to the phone and skip unknown or sensitive formats.
- **Effort M** · Media and files

#### F21 · Share only a chosen window

Let the Mac owner preview and share one chosen window. Pause input and cover the image if focus or capture scope becomes uncertain. Require an explicit local action to widen sharing.

- [ ] Overlap a marked test window with dummy notifications, switch Spaces and open dialogs. No excluded content may reach received frames and no keystrokes may reach another window. Stop on uncertainty.
- Try a narrow allowlist before arbitrary app exclusion. Verify capture and input together. Explain audio and clipboard separately. Darkening a physical display solves a different problem.
- **Effort L** · Session safety, First use

#### F22 · Compare with the last view

Let someone explicitly remember one view, then outline changed regions when they return. Offer a before-and-after comparison and tap to zoom. Show “Layout changed” if the views no longer align.

- [ ] On synthetic dashboards, require a 30% faster median time to find changes without extra misses. Verify expiry and deletion. Never imply a brief event between the two pictures was captured.
- Keep one protected, expiring reference on the viewer by consent. Avoid continuous recording or automatic capture during a network outage.
- **Effort M** · Streaming, Professional work

#### F23 · Move a session between devices

A paired iPad can ask to take over the current iPhone session. After approval, preserve the screen and zoom region, release held input and leave the microphone and audio off.

- [ ] Transfer the test chart 20 times including a mid-transfer disconnect. Keep at most one controller, no stuck input and the same region. A failed transfer must not silently revoke a working device.
- Needs verified device identity, reliable connection status and an explicit ownership decision. No automatic takeover.
- **Effort L** · Displays

#### F24 · Hold the projector picture

While the iPad stays live, hold one frame on the room display. Keep a persistent indicator on the iPad and preview the next picture before resuming.

- [ ] Record a test projector while opening a bright marker window. No marker should appear before confirmation, including across rotation, reconnection or cable removal.
- Verify separate output on physical iPads. If the held frame is lost, blank the external output. Disable the control when separation cannot be guaranteed.
- **Effort M** · Displays

#### F25 · Use the phone as an iPad controller

Prop up an iPad for an unobstructed picture. Approve its paired iPhone as the keyboard and trackpad. Return control to the iPad if the phone disappears.

- [ ] Compare typing, dragging and scrolling on one versus two devices. Require no extra errors, a majority preference for the split setup and release within one second of a lost phone during a drag.
- Build only after session ownership is reliable. Keep exactly one active controller and a visible local recovery action.
- **Effort L** · Displays

#### F26 · Choose among nearby small controls

Tap an area to see a short list of nearby, named controls in large type. Number the choices on the picture and support VoiceOver. Recheck the target on selection.

- [ ] Use 40 adjacent test buttons. Beat zoomed tapping on wrong activations, and never activate a target that moved or disappeared. Include a VoiceOver pass.
- Requires consent and reliable Accessibility information. Exclude secure contexts, avoid collecting window contents and fall back to precision nudging.
- **Effort L** · One-handed use

#### F27 · Adjust either end of selected text

Let a user pick Start or End and adjust a supported selection by character or word without repeating the whole drag.

- [ ] Correct 20 selections in a test editor, including emoji and right-to-left text. Require exact ranges, no text edits and no changes if focus moves.
- Offer only in supported non-secure text controls with reliable range access. Keep selection operations local to the Mac.
- **Effort M** · One-handed use

#### F28 · Review a job’s original output

At the Mac, associate a job with one permitted output file and window. Later the viewer can inspect file size and modification time, open the original result locally or return to that Mac window.

- [ ] Try a synthetic PDF, log and video. Allow only the selected result, match the original bytes and never call a changing or incomplete file finished.
- Build on approved reverse transfers. Expire access and confirm large downloads. Use explicit job status if available, never infer completion from a picture.
- **Effort L** · Professional work

#### F29 · Record a local narration take

Record a take on the phone while watching the Mac. Keep recording through brief video loss. Review, discard or send a chosen audio file for manual placement in an editor.

- [ ] Use a five-minute click track with three interruptions. Require zero missing samples in the local take. Suppress estimated alignment if error exceeds 100 ms against a test flash.
- Requires explicit recording, a visible stop action and confirmed file saving. Keep the original untouched. Never start recording when the live microphone is enabled.
- **Effort L** · Media and files

## Decisions and trade-offs

| Proposal to question | Recommended boundary | Related |
| --- | --- | --- |
| Allow typing during a freeze | Discard new input and release held controls. Never replay input or bypass the hold while the destination is unconfirmed. | F01 |
| Treat a LAN success as proof of remote access | Show separate results for each tested route and time. Never switch based on a familiar name or IP address alone. | F03, F11 |
| Automatically black out selected apps | Test one explicitly chosen window first. Demonstrate that hidden pixels and unintended input are excluded before expanding. | F21 |
| Keep screen history through a dropout | Use one deliberate, expiring comparison frame. It cannot reveal a transient event that vanished in the gap. | F22 |
| Automatically infer that a build or render finished | Prefer a user-selected file or explicit job status. A file changing or a window looking idle is insufficient. | F28 |
| Market 120 fps from the current sample | Compare real motion, small-text reading, input delay and intervals between presented frames. Do not synthesize extra frames to raise a counter. | F17 |

## Open comparison items

The following rows preserve the earlier scope. Links point to the relevant FastPort implementation or documented boundary. These are the open checks from the [original reference](nimvo-reference.md#what-to-learn-from-nimvo). The 43 covered checks stay out of this work list.

### Missing or deliberately excluded (10)

| ID | Earlier check | Build 29 boundary |
| --- | --- | --- |
| B01 | [Fold-aware layout](nimvo-reference.md#deliberate-differences-and-limits) | No dedicated hinge-aware layout. Landscape and portrait layouts already adapt to the available space. |
| B02 | [Darken the physical screens](nimvo-reference.md#deliberate-differences-and-limits) | The temporary display leaves physical monitors visible. Any privacy mode needs a clear local exit and recovery on disconnect. |
| B03 | [Follow the Mac keyboard layout](../iOS/ViewerInputDeck.swift#L138-L153) | Compact Mac keys use QWERTY. System input methods remain available. Match the Mac’s layout when it can be identified. |
| B04 | [Typing preferences and language restoration](../iOS/TouchInputManager.swift#L1269-L1280) | Expose autocorrection and keyboard-language preferences where supported. Check international composition with real keyboards. |
| B05 | [Live Mac status and battery on widgets](../Extensions/ViewerWidgets.swift) | Widgets launch actions. They do not show battery, charging or lock status. Keep sensitive state off a locked screen by default. |
| B06 | [Watch power controls without an open viewer](../Watch/RemoteProtocol.swift#L7-L18) | The current Watch remote uses an active phone session. Independent power actions need a separate trust and confirmation design. |
| B07 | [Host-enforced view-only switch](../Host/HostApp.swift#L161-L207) | Let the Mac owner keep video on while blocking remote input at the host. Hiding the viewer’s controls would be insufficient. |
| B08 | [Wake, lock or sleep the Mac](nimvo-reference.md#deliberate-differences-and-limits) | The viewer has no remote power actions. Treat each as a separate user decision with explicit consent and recovery. |
| B09 | [Unlock a signed-in Mac](nimvo-reference.md#deliberate-differences-and-limits) | Deliberate exclusion. Viewer authentication protects the phone. It does not unlock the Mac. Keep Mac password storage outside this plan. |
| B10 | [In-app release notes](../iOS/HostPickerTools.swift#L257-L334) | Add a short, searchable list of user-facing changes inside the viewer. |

### Partial (12)

| ID | Earlier check | Build 29 boundary |
| --- | --- | --- |
| B11 | [Toolbar and Controls customization](../Shared/Views/ContentView.swift#L1591-L1715) | Favorites can be reordered and input surfaces hidden. The main toolbar and set of menu toggles remain fixed. |
| B12 | [Restore a preferred workspace](viewer-guide.md#choose-a-workspace) | Display choice and size are remembered. A fresh adaptive workspace is manual and macOS decides the final window positions. |
| B13 | [Spotlight by gesture](../Shared/InputManager.swift#L25-L31) | Keyboard shortcuts are available. A direct Spotlight gesture remains a separate option. |
| B14 | [Search the active app’s menus](../Host/MacCommands.swift#L190-L208) | The Mac exposes curated English menu paths. Extend coverage only where the host can recheck the target. |
| B15 | [Record a sequence of shortcuts](../iOS/CommandPalette.swift#L680-L729) | The editor builds up to three chords from pickers. It cannot record a live shortcut sequence. |
| B16 | [Bilingual live typing](../Shared/Views/PasteModalView.swift#L115-L186) | Reviewable dictation uses one selected locale. Keep review available if adding mixed-language or live typing modes. |
| B17 | [Reuse recent dictations](../Shared/Views/ContentView.swift#L638) | Up to 100 submitted drafts stay in the session. Persistent history would require a retention choice and a way to clear it. |
| B18 | [Microphone activation and installation](../Microphone/README.md#manual-installation-and-removal) | The optional driver needs manual installation. Sharing starts explicitly. Keep automatic capture a separate consent decision. |
| B19 | [Dedicated screenshot picker](../Shared/Views/PastePreviewTray.swift) | Screenshots can be sent through Photos. A dedicated picker is missing. |
| B20 | [Authentication across sharing channels](../README.md#architecture) | Pairing protects companion services. The main video, input and bulk channels still need verified peer identity. Keep testing on a trusted network or private VPN. |
| B21 | [VoiceOver connection feedback](../Shared/Views/ContentView.swift#L487-L546) | Some notices are announced. Verify the complete connect, retry and disconnect sequence on devices before treating this as covered. |
| B22 | [Dark and tinted icons](../iOS/Assets.xcassets/AppIcon.appiconset/Contents.json) | Midnight and Sunrise are selectable alternatives. The primary icon lacks dedicated system dark and tinted appearances. |

## What the source confirms

- **What is the viewer actually seeing?** The [first-picture gate](../Shared/StreamSession.swift#L54) and [decoder recovery](../Shared/StreamSession.swift#L1102-L1117) already handle startup and lag. The [liveness test](../Shared/StreamSession.swift#L630-L648) uses a receive timestamp [updated before distinguishing control traffic from video](../Shared/StreamSession.swift#L1469-L1493). F01 is about the picture actually visible after a working session stalls.
- **Where will text land?** The Mac already [rechecks a menu target](../Host/MacCommands.swift#L46-L61). A [reviewed draft](../Shared/Views/PasteModalView.swift#L263-L284) sends text and dismisses the editor. F02 and F07 address destination changes and uncertain delivery for typing. Existing [attachment warnings](viewer-guide.md#move-text-and-files) address a different path.
- **What can a lost device still do?** The [Mac’s revocation dialog](../Host/HostCompanionControls.swift#L19-L26) says video stays on. Pairing and the [base stream](../README.md#architecture) have different trust boundaries. F10 combines shutdown and revocation, while B20 remains necessary.
- **Why does rotation interrupt audio?** The [adaptive desktop controls](../iOS/CompanionSettings.swift#L85-L117) explain that resizing restarts the stream and stops shared audio. F04 changes when the Mac resizes. F05 makes deliberate recovery easier.

## Review trail

Each reviewer received the same 65 checks, viewer guide and anonymized session observations. The reviews provide design hypotheses. User research and performance measurements remain open. The order, effort ratings and risk decisions are editorial recommendations. Each row lists the reviewer’s five proposals in their original order. Repeated IDs show which suggestions were combined.

| Reviewer focus | Proposal IDs | Recommendation |
| --- | --- | --- |
| Streaming | F01, F01, F17, F11, F22 | Avoid fabricated intermediate frames. |
| One-handed use | F13, F12, F26, F27, F16 | Test nearby controls before attempting a full spoken mirror of a Mac window. |
| Session safety | F01, F09, F21, F08, F10 | Avoid automatically guessing which pixels are sensitive. |
| Professional work | F02, F07, F03, F22, F28 | Use explicit job information instead of reading status from the screen. |
| Displays | F04, F06, F23, F24, F25 | Test display finding before expanding simultaneous viewing. |
| Media and files | F18, F19, F05, F20, F29 | Prefer individual confirmed transfers to continuous folder sync. |
| First use | F03, F11, F14, F15, F21 | Prove an actual remote task before advertising a frame rate. |

The two-picture comparison in F22 replaces a suggestion to save a series of frames during outages. F21 narrows two different privacy suggestions to a single-window trial. The earlier standalone terminal, agent approval notifications and rapid workspace switching remain [separate product ideas](nimvo-reference.md#deliberate-differences-and-limits) and are outside the 51-item count.
