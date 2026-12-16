# Nimvo reference and OpenBench viewer roadmap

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
| Trust and recovery | QR pairing, local network, Tailscale, biometric app lock, saved-password unlock for signed-in Macs, menu bar companion, view-only switch and permission guidance. | Preserve existing certificate checks. Treat remote unlock as a separate security design. The [VPN guide](https://nimvo.cwb.sh/guides/control-mac-from-iphone-with-your-own-vpn/) describes more routes than the App Store listing. |
| Discovery | Searchable settings, local practice, VoiceOver connection announcements, nine interface languages, help and release notes. | Teach gestures safely and make settings searchable as options grow. |

US pricing at review was $24.99 annually with a three-day trial or $49.99 lifetime. The companion is free. The vendor advertises up to 60 fps on LAN and one connected Mac at a time. Use actual measurements for any comparison.

## Delivery plan

This first pass targets the iOS viewer. Existing capabilities include direct and relative input, display selection, minimap zoom, peripheral input, clipboard and media staging. Existing support does not imply parity across devices.

| Priority | First increment | Remaining work |
| --- | --- | --- |
| P0 · control | Touch scroll inertia, visible Fit while zoomed, centered zoom bounds, reset on monitor change, one-shot software modifiers alongside existing special keys. | Adaptive virtual display and restoration across disconnects, pointer-following zoom, reconnect reliability, resizable combined controls, latched drag with haptics. |
| P1 · workflow | Gesture practice from the host list and stream settings, isolated from the remote session. | App-aware customizable commands, focus-triggered keyboard, reviewed dictation, clipboard and camera workflow improvements, biometric access, state-aware controls, host preferences, quiet audio and window movement. |
| P2 · integration | Open a saved host from Siri or Shortcuts using the normal viewer connection flow. | Widgets, Control Center, Watch, virtual microphone, optional key sounds, alternate icons, localization and further Pencil, mouse and external keyboard refinements. |

Future differentiation ideas include a native terminal beside the stream, agent status and approval notifications, and fast switching between workspaces. These are proposals.

## Device acceptance checklist

- Zoom to 6× and pan into each corner. Zoom down, tap Fit and change monitors. Verify video, pointer and click positions agree after each operation.
- Flick a page in direct and trackpad modes. Check direction and deceleration. Interrupt with a tap, backgrounding, changing modes or disconnecting. Check that physical trackpads do not glide twice.
- Tap Command then Z, Shift then an arrow, and Command plus Shift then Z. Verify the following character is plain. Toggle a modifier twice, dismiss the keyboard and test international text entry.
- Open gesture practice. Complete lessons, retry, rotate and dismiss. Verify no clicks, drags or scroll events reach the host.
- Run Open Saved Host from a cold launch and from the picker. Try a deleted host and an active session. Confirm normal trust prompts and verify that a rejected request never opens later.
