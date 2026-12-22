# Nimvo feature and interface reference

The [FastPort product backlog](fastport-product-backlog.md) tracks the 22 open comparison items and 29 additional proposals separately.

Reviewed 16 December 2026 against [Nimvo](https://nimvo.cwb.sh/) 1.9 and Companion 0.25.2. Evidence comes from public demos, guides and [App Store version history](https://apps.apple.com/us/app/nimvo-remote-control/id6826649334). Performance, privacy and reliability are developer claims. The demos span releases and may show older controls.

## What to learn from Nimvo

The most useful design question is how much of the remote desktop a person can operate with one thumb. Preserve a large picture for reading, offer precise relative movement for small targets, then bring typing and application commands within reach when needed.

| Area | Observed or documented behavior | Design implication for OpenBench |
| --- | --- | --- |
| [Session layout](https://nimvo.cwb.sh/assets/demos/full-demo-v1.mp4) | Portrait stacks video and input. A draggable divider, collapsible controls and a floating full-screen toolbar reclaim space. iPad and folded layouts adapt to available height. | Keep common actions reachable in landscape, Split View and with the keyboard open. |
| [Displays](https://nimvo.cwb.sh/blog/iphone-duo-mini-mac/) | Named screens, resolution labels, phone-shaped virtual desktop, four text-size presets from 960 × 600 to 1440 × 900 at 2×, optional fixed shape, darkened monitors and window relocation. | Separate client magnification from host resizing. Preserve the user's physical workspace and provide an explicit restore action. Test recovery after abrupt network loss. |
| [Pointer](https://nimvo.cwb.sh/guides/use-iphone-as-mac-trackpad/) | Direct touch, dedicated pad or whole-screen relative control. Two fingers scroll or right-click. Drag lock combines a border, lock symbol, haptic and release hint. | Make mode and drag state visible. Allow lifting and repositioning during long drags. Always release on interruption. |
| [Navigation](https://nimvo.cwb.sh/guides/switch-mac-monitors-from-iphone/) | Fit on monitor change, zoom dial, pointer following, Mission Control and Spaces. | Give every magnified view an obvious route back to the whole display. |
| [Keyboard](https://nimvo.cwb.sh/assets/demos/mac-keys-v1.mp4) | System and Mac layouts, sequential modifiers, key sounds, language restoration, physical accessories and focus-driven keyboard presentation. | One-handed chords should work without leaving any keys held remotely. Preserve international text input. |
| [Commands](https://apps.apple.com/us/app/nimvo-remote-control/id6826649334) | Active-app keys, menu search, pinning, recorded sequences up to three steps, long-press editing and per-Mac ordering. | Prioritize actions appropriate to the current app. For a terminal, consider Interrupt, Escape and Tab. Confirm the target before executing a command. |
| [Voice](https://nimvo.cwb.sh/guides/use-iphone-as-mac-microphone/) | Bilingual local dictation, reusable history, separate finish and submit actions. A virtual microphone offers temporary or automatic routing and restores the old input. | Keep review separate from submission. Show when audio is flowing and offer a visible stop action. |
| Transfer | Mac audio with local mute, text clipboard, paperclip menu for camera, photos, video, screenshots and files. | Preview destination and attachment size before sending. |
| System integration | Named hosts, Siri, Shortcuts, Control Center, status-aware widgets, battery, Watch preview and power commands, Pencil drawing. Sleep stays off the widget to avoid accidental interruption. | Start with saved-host launch. Keep disruptive actions away from incidental taps. |
| Trust and recovery | QR pairing, local network, Tailscale, biometric app lock, saved-password unlock for signed-in Macs, menu bar companion, view-only switch and permission guidance. | Explain which channels pairing protects and keep local app protection separate from remote sign-in. The [VPN guide](https://nimvo.cwb.sh/guides/control-mac-from-iphone-with-your-own-vpn/) describes more routes than the App Store listing. |
| Discovery | Searchable settings, local practice, VoiceOver connection announcements, nine interface languages, help and release notes. | Teach gestures safely and make settings searchable as options grow. |

US pricing at review was $24.99 annually with a three-day trial or $49.99 lifetime. The companion is free. The vendor advertises up to 60 fps on LAN and one connected Mac at a time. Use actual measurements for any comparison.

## Interaction details worth keeping

The [public session demo](https://nimvo.cwb.sh/assets/demos/full-demo-v1.mp4), [trackpad guide](https://nimvo.cwb.sh/guides/use-iphone-as-mac-trackpad/) and [release notes](https://apps.apple.com/us/app/nimvo-remote-control/id6826649334) show how several small decisions work together.

- **Make the active surface obvious.** A lit key indicates direct touch. A thumb can steer a relative pointer without obscuring it. Hiding the pad gives the picture more room, and the picture itself can take over tracking. Pointer speed carries across surfaces. A slow drag starts at the pointer.
- **Support work with one hand.** A latched drag survives lifting a thumb. Tap to drop. A modifier can wait for the next key. Put frequent actions on the edge of the thumb area, with optional switches accessible from the controls menu. Reserve a way back to Fit whenever the user zooms.
- **Adapt to the task.** Nimvo describes keyboard layouts that follow the Mac, including AZERTY and QWERTZ, autocorrection preferences, physical input and a keyboard that can follow text focus. Its app shortcuts and reorderable keys reduce trips to small Mac menus. Gestures reach window overviews, desktops and Spotlight.
- **Separate speech from submission.** The vendor describes live text, two language choices, an indicator beside the transcript, an explicit Return action and a 100-entry history. Its virtual microphone has separate routing and automatic-use options. Local Mac audio can be silenced while listening on the phone.
- **Handle interruptions deliberately.** A workspace can resume with the preferred screen configuration. Window actions target the viewed screen or cycle to the next one. A MacBook battery reading and lock-aware widget actions can save opening a session. The Watch offers quick power controls, a screen check and entry points on the wrist.
- **Teach the cause of confusing input.** Their [FAQ](https://nimvo.cwb.sh/) explains that the Mac scrolls the content under its pointer. It distinguishes a missing permission from the wrong input mode or a misplaced pointer. The pairing guide separates same-network setup from optional remote access. The app also offers dark and tinted icon treatments.

[Published requirements and privacy claims](https://nimvo.cwb.sh/) include iOS/iPadOS and macOS 26+, Intel or Apple silicon Macs, encrypted authenticated connections, no vendor relay, no account and no tracking SDKs. Fold-aware layouts have a separate version requirement. These are vendor statements. The review used public material only.

## What OpenBench implements

The main mobile viewer is branded **FastPort**. See the [illustrated viewer guide](viewer-guide.md) for paths through the product and the [verification record](viewer-verification.md) for test coverage. Existing streaming, discovery, Pencil and display support were extended in both Xcode projects.

| Priority | Flow | Implementation and boundary |
| --- | --- | --- |
| P0 | Start and recover | Discovery, saved host names, address and port validation, retry countdown, immediate retry and cancellation. Controls wait for a fresh decoded picture, including after changing displays. |
| P0 | Point and drag | Direct touch, whole-screen relative input or a separate pad. Tracking speed, two-finger gestures, momentum, a hold-to-lock drag with haptic and visual feedback, and release on interruption. |
| P0 | See and type | Pointer-following magnification, clamped minimap, Fit, compact controls, resizable Mac keys and trackpad, single-use modifiers, navigation keys and the native system keyboard for international input. The compact letter layout is QWERTY. |
| P0 | Fit the Mac to a phone | Paired, temporary HiDPI desktop with four long-edge sizes. Follow the visible picture area or use 16∶10. Release it explicitly or on session teardown. A brief restart lease lets a resized stream return. Physical screens and the separately configured persistent virtual display stay in place. |
| P1 | Find the right command | Manual app presets, automatic context from the paired Mac, per-app and per-Mac favorites, searchable shortcuts, one to three chords and reordering. The Mac exposes a curated set of common English menu paths and rechecks their target. Text-focus and focused-window movement require macOS Accessibility. |
| P1 | Review before sending | On-device dictation with locale selection, editable text and up to 100 voice submissions for the current session. Type, Type and Return, or copy text to the paired Mac. Clipboard opt-ins and explicit media staging include size, destination, cancellation and uncertain-delivery feedback. |
| P1 | Work across devices | Per-host profiles, saved aliases, searchable settings, a local gesture course, visible media controls, optional Mac audio and quiet mode, monitor switching and external display input routing. Device authentication protects the local viewer. |
| P2 | Launch from the system | Saved hosts via Siri and Shortcuts, a Home Screen launcher, privacy-preserving Lock Screen entry and an iOS 18+ Control Center entry. Launchers resolve the host in the foreground viewer. |
| P2 | Use the Watch | One active iPhone viewer can accept slide navigation and Mission Control. With separate permission, Look retrieves one fresh frame that expires on the Watch. |
| P2 | Accessories and appearance | Pencil samples and hover, hardware keyboard and pointer handling, optional synthesized key clicks, a separately built virtual microphone driver, [two alternate icons](alternate-icons.md) and [nine languages](../Localizations/README.md). |

### Deliberate differences and limits

- **Privacy and control.** The viewer never stores a Mac login password. Face ID, Touch ID or passcode protects the viewer on the phone or iPad. This work excludes remote password entry, wake, lock, sleep, unattended Watch commands and battery widgets.
- **Transport.** Pairing protects the extra companion features. The existing video, pen and bulk-transfer QUIC configuration uses development-mode peer authentication settings. It does not establish the identity of the Mac. Use a trusted network or private VPN and review the transport before distribution.
- **Display behavior.** Releasing a temporary monitor leaves macOS responsible for arranging its windows. Physical monitor blanking, guaranteed window placement restoration and fold-specific hardware behavior are outside this implementation. The macOS host uses its pre-existing private virtual display integration.
- **Media.** Dictation requires a supported local recognizer. A user selects the language and reviews the draft before sending it. Microphone forwarding is explicit and requires the optional [Mac driver](../Microphone/README.md). Audio and screen permissions still belong to the operating system.

A terminal beside the stream, notifications for agent approvals and fast workspace switching remain separate product ideas.
