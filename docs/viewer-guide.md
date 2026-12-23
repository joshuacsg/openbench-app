# FastPort viewer guide

Use FastPort to operate a Mac from an iPhone or iPad. The examples below use an isolated simulator and a moving test chart. No personal desktop is shown.

## Connect to a Mac

1. Start **FastPort Host** on the Mac. It needs a compatible `flux-host` executable. Grant Screen Recording for the picture and Accessibility for remote input when prompted. See the [build instructions](../README.md#build).
2. For adaptive displays, app context, paired clipboard or audio, follow [Pair the companion](#pair-the-companion) before starting the stream. Basic viewing and input work independently.
3. Turn on **Stream** in the Mac menu bar. On the viewer, allow Local Network discovery. Tap the Mac under **Discovered**, or choose **Connect by IP** and enter its address or hostname. Only change the two ports under Advanced when the host uses different ones. Across networks, use a reachable private address on your VPN.
4. The viewer remembers resolved addresses. Long-press a saved Mac or use the row actions to rename it. **No reply** means the discovery check did not return a response. The row remains selectable. **Practice gestures** works with no connection.

**Use a trusted network.** The existing flux video and input channels use encrypted QUIC with peer authentication disabled for development. For a paired address, the viewer waits for the paired link to confirm that the video comes from your Mac, then shows **Verified Mac**. Other addresses show **Not verified**. The Mac does not check the viewer yet, so anyone who can reach the streaming ports can connect. Keep those ports off the public internet.

<p>
  <img src="viewer/ipad.png" alt="German iPad host picker with pairing, address entry and practice" width="300">
  <img src="viewer/accessibility.png" alt="Spanish host picker with accessibility text sizes and a simplified header" width="300">
</p>

The host picker makes the next actions available even with no discoverable Mac. With large accessibility text, the illustration gives way to the controls. The gear opens searchable settings, including the connection guide, what’s new, app icon and local viewer protection.

## Pair the companion

1. Turn **Stream** off. Wait for the streaming process to exit, then choose **Pair iPhone or iPad…** in the Mac menu. Read the access description and choose **Show pairing code**. Keep the code private. A paired viewer can request audio, a temporary display and active app information, move a window and send clipboard content.
2. In the viewer, choose **Pair Mac**. Scan the QR code or enter the code manually. Check the Mac’s IPv4 or IPv6 address without a port. Pairing is saved to Keychain for that address. A hostname alone is insufficient. If you also use a VPN address, pair that address separately.
3. Close the code on the Mac, turn **Stream** on and connect to the saved Mac. Tap the **fps / latency** indicator to open **Mac companion**. Confirm it reports a connection. If unavailable, verify the address and whether TCP 9003 is reachable on the private network. Without that link the picture stays covered. **View without verifying** shows it with input off. A host process restart briefly pauses the link.
4. Use **Forget pairing** to remove this address on the viewer. Use **Revoke access** on the Mac to retire the shared key for all viewers. Only one paired viewer can use these extra features at a time.

**Viewer protection** uses the device’s Face ID, Touch ID or passcode. It disconnects the protected viewer in the background and limits exposure of saved host names in suggestions. It leaves macOS login under the Mac’s control. FastPort does not ask for a Mac login password.

## Point, type and zoom

<p>
  <img src="viewer/deck.png" alt="Phone showing the test desktop, QWERTY keys and separate trackpad at once" width="210">
  <img src="viewer/zoom.png" alt="Three times magnification with a minimap and visible trackpad below it" width="210">
  <img src="viewer/transfer.png" alt="Send tray with a photo, destination and size above the send button" width="210">
</p>

| Task | How |
| --- | --- |
| Click directly | With **Screen as trackpad** off, touch the desired spot on the picture. Use two fingers for a secondary click. |
| Aim precisely | Turn on **Screen as trackpad** or **Separate trackpad**. Slide to aim and tap to click. Scroll with two fingers over the content beneath the Mac pointer. Touch again to interrupt the glide. |
| Drag across a large desktop | On the pad, tap and immediately drag, or hold still until the drag lock appears. With the lock engaged, lift and reposition your thumb as needed. Tap once to drop. |
| Use one thumb | In **Controls**, set **Thumb controls** to the left or right edge. Drag the strip to scroll what is under the Mac pointer. Tap the button below it, then tap the target once to right-click. Tap the button again to cancel. |
| Click a small target | In **Controls**, turn on **Precision nudge**. Tap **Nudge**, aim, then use the arrows to move the pointer one Mac point at a time and press **Click**. With direct touch, tapping the picture only aims until you tap **Done**. |
| Open Spotlight | In **Controls**, turn on **Four-finger tap opens Spotlight**, then tap a trackpad surface with four fingers. The same command is under **Shortcuts**. Both send Command-Space. |
| Cancel a Finder drag | Trial, off by default in **Controls**. With a paired Mac and Finder in front, **Cancel drag** appears while an item is locked. Check the Mac afterwards. Leaving the app or losing the connection still drops the item. |
| Read small text | Zoom or use the minimap’s percentage control. Drag the viewport in the minimap. **Follow pointer when zoomed** keeps the pointer in view. **Fit** returns to the whole display. Changing monitors also resets magnification. |
| Type a shortcut | Open **Mac** keys and tap a modifier followed by the key. Try Command, Shift, Z. The next plain character should remain plain. Tap an armed modifier again to clear it. With a paired Mac on the current host, the keys and shortcuts follow the Mac’s keyboard layout and the space key names it. Otherwise shortcuts assume a US layout on the Mac. |
| Change input size | Drag the grabbers above the keys and pad. The picture keeps a minimum amount of room. Use the system keyboard for alternate languages and input methods, or use hardware input. |
| Find a command | Tap the Command symbol. Search, choose a manual app preset or use the paired app context. Open a row’s options to customize, pin, move or edit it. A custom shortcut can send one to three key combinations. **Record shortcuts** in its editor takes them from a keyboard or the on-screen keys without sending anything to the Mac. Check the focused target before running it. |
| Learn safely | Open **Practice gestures** from the picker or stream settings. Practice click, drag and drop, right-click and scroll locally. |

A new viewer starts with a short toolbar: connection status, keyboard, send, **More** (the ellipsis) and Close. **More** opens the full toolbar and **Fewer controls** returns to the short one. If you used FastPort before this version, you keep the full toolbar. Change it at any time under **Controls ▸ Toolbar**. **Customize toolbar** hides, shows and reorders the buttons for one Mac. Connection, sharing, display and Close buttons always stay visible.

Turn the phone sideways to place the picture beside the keys and pad on a short, wide screen. **Hide controls** gives the picture more room. Tap the ellipsis on the picture to bring the toolbar back.

Open **Controls** for tracking speed, drag lock, pointer following, separate pad, click sounds, clipboard and Watch settings. The viewer stores layout and pointer preferences by host name and video port. A saved nickname only changes the label.

## Choose a workspace

The display button selects an individual monitor or the combined desktop when more than one is available. FastPort remembers the selection and can fall back to a display name after the Mac assigns a new ID. On iPad, the external display controls also support using the device as the input surface for another screen.

In **Mac companion**, choose **Start adaptive display** on a supported Mac. Pick a long edge of 960, 1120, 1280 or 1440 points. A smaller desktop makes text larger. **Match the viewer’s shape** adjusts to the space available after opening Mac keys or the trackpad, hiding controls or rotating. **More** and **Fewer controls** don’t resize it. The short toolbar can leave narrow bars above and below the picture instead. Turn it off for a 16∶10 desktop. External monitor arrangements and adaptive displays are separate modes.

- Creating or resizing this monitor briefly restarts streaming. Audio stops and requires an explicit restart. The viewer reconnects and selects the temporary screen once the host reports it.
- Use **Move focused window** for the selected or next display. This requires macOS Accessibility. Only supported windows can move. **Show keyboard for text fields** also requires a supported focus context. Secure fields are excluded.
- Tap **Restore Mac workspace** to remove the temporary monitor. Disconnecting also releases it. A host restart keeps it for up to 20 seconds while waiting for the stream to reattach. macOS controls the final placement of windows. An independently configured persistent virtual display stays separate.

## Move text and files

Open the paperclip menu. **Type or dictate** keeps the draft on this device until you choose how to send it. Select a supported on-device speech recognition language, review the text, then choose **Type** or **Type and Return**. The latter can submit a command. Embedded newlines also prompt for confirmation.

- With a paired Mac, the draft is bound to the app, window and text field that have the focus when you open **Review text**. The sheet names them. FastPort Host checks them before the first character, before every chunk of up to 20 characters and before every Return. If anything changed, it stops and your draft stays on the device. The open document is compared only before the first character, because a draft can change it: `cd` does in a terminal, and live search does in a browser. Choose **Review new target**, then **Use this target** to continue. Password fields are always refused. So is any app that has Secure Keyboard Entry on.
- The check has limits. It can’t tell apart tabs that share one field. An app can also move its own focus after a character is posted but before the app handles it. “Typed” means the Mac posted the keys, not that the app accepted them.
- **Destination not checked** means the viewer is unpaired or the Mac runs an older host. That text goes wherever the focus is, and the Mac doesn’t confirm it.
- **Delivery unknown** means the connection dropped before the Mac answered. FastPort never sends the draft again by itself. After reconnecting it asks a paired Mac once what happened. The Mac keeps the last eight outcomes for two minutes. **The Mac did not receive this draft** appears only when the Mac still has every outcome since that send. Check the Mac, then choose **Open draft** or **Discard**. The draft is kept in memory only and is gone when you close the stream.
- To dictate in two languages, open the globe menu and pick a **Second language**. While dictating, tap the other language to go on in the same draft. Wait until “Switching…” is gone, because words spoken in that moment can be missed. If a language can’t run on the device, the sheet says so. FastPort never downloads one.
- Under **Controls ▸ Keyboard and clipboard**, **Correct reviewed text** and **Capitalize sentences in reviewed text** are off by default. **Keyboard language** picks the iOS keyboard that opens first. Text typed live is never corrected. Use **Review text** for Chinese, Japanese and Korean, because live typing is untested with keyboards that compose characters.
- The clock button opens **Dictation history** with up to 100 dictated drafts you sent. **Keep history** is **This session** by default. A longer period stores them on this device only, outside backups.

- **Copy to Mac** writes reviewed text to the paired Mac clipboard without typing it. Use this for longer drafts. Text input must fit one control datagram. Paired clipboard text is capped at 16 KiB.
- On the Mac, **Offer to undo a replaced clipboard** is off by default. When on, the host keeps the plain text that **Copy to Mac** replaced in memory for up to two minutes. Use **Undo** on the viewer or **Restore previous clipboard** on the Mac. The old text never leaves the Mac. Styled text, files, images and private items are not kept, and anything newer on the clipboard wins. A copy made in the instant between the check and the restore can still be lost. Attachments offer no undo.
- For the reverse direction, enable **Receive copied text from Mac** in Controls. The Mac can send a single copy or share new text copies for this session. Shared copies go to the local device clipboard. Automatic sharing excludes common concealed, transient and file pasteboard types. Leave sharing off when handling sensitive text.
- **Review clipboard**, **Screenshots**, **Photos and videos**, **Files** and, on supported devices, **Camera** stage content for review. **Screenshots** opens the system picker with only your screenshots. FastPort doesn’t ask for photo library access. Check the destination, size and active Mac app. Sending an attachment requests a paste into the focused app. Photos become PNG. Use Files to preserve original bytes.
- The tray accepts up to 50 MiB total. A metered connection prompts before transfer. Items go one at a time. Stop cancels outstanding work and leaves unsent items in the tray. **Check the Mac before retrying** because bytes already delivered cannot be recalled. Transport completion cannot confirm that the receiving app accepted the paste.

## Audio and microphone

**Listen to Mac audio** plays system audio on the viewer. On macOS 14.2 or newer, **Quiet on Mac** can silence local playback during capture. Enable audio permissions if requested. The stream uses 24 kHz mono audio. Optional synthesized key clicks are muted when listening or sending microphone audio.

The reverse direction requires the separately built, signed and installed [FastPort Microphone driver](../Microphone/README.md). Enable **Use this microphone on Mac** and select FastPort Microphone in the receiving app. **Use as Mac’s default input** is optional. Stopping restores the previous device when still available and FastPort remains selected. Check the Mac input after an unexpected shutdown. A visible stop action remains available even with collapsed controls.

## Launchers and Apple Watch

Use **Open Saved Host** in Shortcuts or Siri. The small Home Screen widget can open the last saved host or gesture practice. Lock Screen widgets open the app without showing a Mac name or session details. On iOS 18 and later, Control Center can open the last saved host. The foreground viewer resolves the current list and applies its protection setting.

<img src="viewer/look.png" alt="Apple Watch showing a single frame of the test desktop and Tap to dismiss" width="180">

Keep one session active on the paired iPhone. Enable **Allow Apple Watch controls** to use Previous slide, Next slide or Mission Control. Enable **Allow Watch snapshots** separately to use **Look**. It requests a fresh frame. Tap to dismiss or let it expire after five seconds. Permission ends when leaving the app, switching displays or disconnecting. There is no continuous Watch stream.

## When the picture stops

Connection feedback distinguishes dialing, waiting for a first frame and a failed connection. If a transport connects without delivering video, **Retry now** appears after three seconds. During an outage the viewer retries with a capped delay and shows a countdown. Close cancels reconnection. If a paired service fails independently, use **Try again** in Mac companion. Audio and microphone sharing require a deliberate restart.
