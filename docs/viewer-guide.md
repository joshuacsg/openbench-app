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

The host picker makes the next actions available even with no discoverable Mac. With large accessibility text, the illustration gives way to the controls. The gear opens searchable settings, including the connection guide, what’s new, app icon, support report and local viewer protection. On iOS and iPadOS 18 or later, the **Classic** icon has its own dark and tinted versions. Pick the look in Home Screen customization.

## Pair the companion

1. Turn **Stream** off. Wait for the streaming process to exit, then choose **Pair iPhone or iPad…** in the Mac menu. Read the access description and choose **Show pairing code**. Keep the code private. A paired viewer can request audio, a temporary display and active app information, move a window, type reviewed text and send clipboard content. Files, app menu search, nearby controls and screen covers stay off until you [allow them on the Mac](#control-sharing-from-the-mac).
2. In the viewer, choose **Pair Mac**. Scan the QR code or enter the code manually. Check the Mac’s IPv4 or IPv6 address without a port. Pairing is saved to Keychain for that address. A hostname alone is insufficient. To add a VPN address, [verify it from the connected Mac](#use-another-network).
3. Close the code on the Mac, turn **Stream** on and connect to the saved Mac. Tap the **fps / latency** indicator to open **Mac companion**. Confirm it reports a connection. If unavailable, verify the address and whether TCP 9003 is reachable on the private network. Without that link the picture stays covered. **View without verifying** shows it with input off. A host process restart briefly pauses the link.
4. Use **Forget pairing** to remove the pairing from the viewer for every approved address of this Mac. On the Mac, choose **Revoke**, then **Revoke access**, to retire the shared key for all viewers. This also ends a shared job and turns off file saving and file requests. Only one paired viewer can use these extra features at a time.

**Viewer protection** uses the device’s Face ID, Touch ID or passcode. It disconnects the protected viewer in the background and limits exposure of saved host names in suggestions. It leaves macOS login under the Mac’s control. FastPort does not ask for a Mac login password.

### Use another network

With **Verified Mac** showing, open **Mac companion ▸ Networks**, choose **Add address…**, enter the other IP address and tap **Verify and add**. You can also verify an address the viewer suggests. The viewer checks for the same pairing at that address over TCP 9003. You can approve up to four addresses. Devices paired with the same Mac share a key, so keep using a trusted network.

With **Switch automatically** on, the viewer can try another approved address when a connection fails. To switch yourself, choose **Use this address** in the row menu. Check the picture when it returns. Start listening and sharing the microphone again only if you need them.

### Move the Mac companion to another device

On a second paired device, open **Mac companion** and tap **Ask to move it here**. Compare the codes on the two devices before you approve. Choose **Move to …** on the current device or approve on the Mac. Choose **Keep here** to decline. An unanswered request expires after 30 seconds.

This moves access to features such as audio, clipboard and menus. Other viewers can still see the stream and the current engine still accepts pointer and keyboard input from connected viewers. To end access, stop **Stream** on the Mac.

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
| Press a small control by name | Tap **Nearby controls** (the target symbol), choose **Find nearby controls** and tap near the one you want. That tap is not sent as a click. Then tap its number or its row to press it once. **List controls near the pointer** needs no aimed tap. This needs a paired Mac, one selected display and the owner’s permission on the Mac. |
| Adjust a text selection | Select some text on the Mac, then tap **Adjust selection**. Choose **Start of selection** or **End of selection** and move it by a word or a character. The button appears while a paired Mac reports a focused text field. Some apps don’t support it. |
| Cancel a Finder drag | Turn on **Cancel Finder drags (trial)** in **Controls**. It is off by default. With a paired Mac and Finder in front, **Cancel drag** appears while an item is locked. Check the Mac afterwards. Leaving the app or losing the connection still drops the item. |
| Read small text | Zoom or use the minimap’s percentage control. Drag the viewport in the minimap. **Follow pointer when zoomed** keeps the pointer in view. **Fit** returns to the whole display. Changing monitors also resets magnification. |
| Type a shortcut | Open **Mac** keys and tap a modifier followed by the key. Try Command, Shift, Z. The next plain character should remain plain. Tap an armed modifier again to clear it. With a paired Mac on the current host, the keys and shortcuts follow the Mac’s keyboard layout and the space key names it. Otherwise shortcuts assume a US layout on the Mac. |
| Change input size | Drag the grabbers above the keys and pad. The picture keeps a minimum amount of room. Use the system keyboard for alternate languages and input methods, or use hardware input. |
| Find a command | Tap the Command symbol. Search, choose a manual app preset or use the paired app context. If the Mac’s owner allows it, two or more characters also search the menus of the active app. FastPort asks before it runs a menu item that isn’t on its built-in list. Finder and password managers are left out. Open a row’s options to customize, pin, move or edit it. A custom shortcut can send one to three key combinations. **Record shortcuts** in its editor takes them from a keyboard or the on-screen keys without sending anything to the Mac. Check the focused target before running it. |
| Learn safely | Open **Practice gestures** from the picker or stream settings. Practice click, drag and drop, right-click and scroll locally. |

A new viewer starts with a short toolbar: connection status, keyboard, send, **More** (the ellipsis) and Close. **More** opens the full toolbar and **Fewer controls** returns to the short one. If you used FastPort before this version, you keep the full toolbar. Change it at any time under **Controls ▸ Toolbar**. **Customize toolbar**, in the same place, hides, shows and reorders the buttons of the full toolbar for one Mac. Connection, sharing, display and Close buttons always stay visible. With the short toolbar, tap **More** first to reach **Controls**, the Command symbol, the map and the other buttons named in this guide.

Turn the phone sideways to place the picture beside the keys and pad on a short, wide screen. **Hide controls** gives the picture more room. Tap the ellipsis on the picture to bring the toolbar back.

Open **Controls** for tracking speed, drag lock, pointer following, separate pad, click sounds, clipboard and Watch settings. The viewer stores layout and pointer preferences by host name and video port. A saved nickname only changes the label.

If a paired Mac reports its keyboard layout, **Controls ▸ Keyboard and clipboard ▸ Match the Mac’s keyboard layout** lets the on-screen Mac keys and shortcuts follow it. A shortcut that needs a key the viewer can’t map stops. Your iOS keyboard keeps its own layout.

## Compare with an earlier view

Tap the map to open the overview, then its bookmark. **Remember this view** keeps one picture of the current display on this device for 8 hours. Later, choose **Compare with** and the saved time to see both pictures with the changed areas outlined. If the display or window layout is too different, FastPort says **Layout changed** and shows the pictures side by side.

You see two moments only. Anything that appeared and went away in between is not shown. A new picture replaces the old one. Delete it with **Delete saved view** in the bookmark menu, in the comparison or in Settings.

## Choose a workspace

The display button selects an individual monitor or the combined desktop when more than one is available. FastPort remembers the selection and can fall back to a display name after the Mac assigns a new ID. On iPad, the external display controls also support using the device as the input surface for another screen. While the monitor shows its own FastPort picture, **Hold picture** in the same menu freezes the monitor and leaves the iPad live. **Preview and resume** shows what the room would see before you choose **Show this to the room**. Keep FastPort open while the picture is held.

In **Mac companion**, choose **Start adaptive display** on a supported Mac. Pick a long edge of 960, 1120, 1280 or 1440 points. A smaller desktop makes text larger. **Match the viewer’s shape** gives the display the shape of the space available when it starts. Turn it off for a 16∶10 desktop. Rotating, opening Mac keys or hiding controls afterwards only refits the picture on this device. When the shapes no longer match, tap **Resize Mac to fit** on the picture, or turn on **Resize automatically**. **More** and **Fewer controls** never ask for a new shape. The short toolbar can leave narrow bars above and below the picture instead. External monitor arrangements and adaptive displays are separate modes.

- Creating or resizing this monitor briefly restarts streaming. Shared audio stops, so **Resize Mac to fit** asks first while sound is on. The viewer reconnects and selects the temporary screen once the host reports it.
- **Start when I connect** creates the display each time you connect to this Mac. Tap **Skip** to keep the current display for one session. macOS decides where windows go.
- Use **Move focused window** for the selected or next display. This requires macOS Accessibility. Only supported windows can move. **Show keyboard for text fields** also requires a supported focus context. Secure fields are excluded.
- **Darken the Mac’s screens** puts black covers on the Mac’s own screens while every viewer shows the temporary display. The owner has to allow it on the Mac first, and the host needs Accessibility. **It does not lock the Mac.** Anyone there can remove the covers with a click or key press. They also come off when you disconnect, when the display changes and after one hour.
- Tap **Restore Mac workspace** to remove the temporary monitor. Disconnecting also releases it. A host restart keeps it for up to 20 seconds while waiting for the stream to reattach. macOS controls the final placement of windows. An independently configured persistent virtual display stays separate.

With a paired Mac that has Accessibility allowed, a button such as **Show on Studio Display** appears when the focused window is on a display you are not viewing. Tap it to switch the picture, then **Back** to return. No window moves. Turn this off with **Point to dialogs on other displays** in Mac companion.

## Move text and files

Open the paperclip menu. **Type or dictate** keeps the draft on this device until you choose how to send it. Select a supported on-device speech recognition language, review the text, then choose **Type** or **Type and Return**. The latter can submit a command. Embedded newlines also prompt for confirmation.

- With a paired Mac, the draft is bound to the app, window and text field that have the focus when you open **Review text**. The sheet names them. FastPort Host checks them before the first character, before every chunk of up to 20 characters and before every Return. If anything changed, it stops and your draft stays on the device. The Mac compares the open document only before the first character. Typing can change the document, for example when you run `cd` in a terminal or search in a browser. Choose **Review new target**, then **Use this target** to continue. Password fields are always refused. So is any app that has Secure Keyboard Entry on.
- The check has limits. It can’t tell apart tabs that share one field. An app can also move its own focus after a character is posted but before the app handles it. “Typed” means the Mac posted the keys. Check the result in the app.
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
- **Save to Mac** appears above the tray when the paired Mac has a folder for your files. It saves them there one at a time and never opens or replaces a file. **Saved as** means that the Mac wrote the whole file and it matched. After **Unknown**, tap **Check** before you send the file again. Photos from the library are saved as PNG.
- **Get file from Mac** appears in the paperclip menu when the owner allows it. Select one file in Finder, tap it and check the name and size before you choose **Get file**. The limit is 500 MB. **Preview**, **Save to Files…** or **Share…** the copy before you close the sheet, because closing deletes it.
- **Shared job** appears in Mac companion while the Mac shares one output file from a long task. It shows the size and the last change. FastPort never decides that a job is finished. It only repeats what the job’s own script reported. **Get original** fetches the file.

## Audio and microphone

**Listen to Mac audio** plays system audio on the viewer. On macOS 14.2 or newer, **Quiet on Mac** can silence local playback during capture. Enable audio permissions if requested. The stream uses 24 kHz mono audio. Optional synthesized key clicks are muted when listening or sending microphone audio.

When Mac audio stops by itself, a card on the picture and in Mac companion gives the reason and offers **Resume listening**. It asks before it moves from headphones to the speaker, and it never turns the microphone on.

The reverse direction requires the separately built, signed and installed [FastPort Microphone driver](../Microphone/README.md). Enable **Use this microphone on Mac** and select FastPort Microphone in the receiving app. If the switch is missing, choose **Phone microphone…** in the FastPort Host menu to see which step is left. No current build includes an installer for the driver. **Use as Mac’s default input** is optional. Stopping restores the previous device when still available and FastPort remains selected. Check the Mac input after an unexpected shutdown. A visible stop action remains available even with collapsed controls.

**Record narration** (the waveform button) records your voice on this device only. Mac audio stops while it records. After **Stop**, play the take, then choose **Keep** or **Discard**. Kept takes are listed under **Takes** in Settings, where you can share them as WAV files. They are not sent to the Mac and not lined up with the picture.

## Launchers and Apple Watch

Use **Open Saved Host** in Shortcuts or Siri. The small Home Screen widget can open the last saved host or gesture practice. Lock Screen widgets open the app without showing a Mac name or session details. On iOS 18 and later, Control Center can open the last saved host. The foreground viewer resolves the current list and applies its protection setting.

<img src="viewer/look.png" alt="Apple Watch showing a single frame of the test desktop and Tap to dismiss" width="180">

Keep one session active on the paired iPhone. Enable **Allow Apple Watch controls** to use Previous slide, Next slide or Mission Control. Enable **Allow Watch snapshots** separately to use **Look**. It requests a fresh frame. Tap to dismiss or let it expire after five seconds. Permission ends when leaving the app, switching displays or disconnecting. There is no continuous Watch stream.

## Check before you leave

1. Connect to the paired Mac over the route you will use, such as your VPN on cellular.
2. On the Mac, choose **Remote check…** in the FastPort Host menu. Stream must be on. A small test window opens.
3. On the viewer, tap the connection status, then **Remote check** and **Run remote check**. Pick the code you see, tap the target and type the word.

The check covers the picture and the paired link on one route at one time. It sends no mouse or keyboard input, so try those in the viewer yourself. It warns you when the Mac is on battery or set to sleep, but it doesn’t keep the Mac awake. Disconnect an external monitor before you start.

## When the picture stops

If the picture is out of date, FastPort stops sending taps and keys. The picture dims and a card says **Picture paused. Input stopped.** Nothing you tapped meanwhile is sent later. When the card says that the picture is current, check it and tap **Resume**. Mac audio can keep playing. A single tap on an old picture is dropped with **Not sent. The picture was out of date. Try again.**

Connection feedback distinguishes dialing, waiting for a first frame and a failed connection. If a transport connects without delivering video, **Retry now** appears after three seconds. During an outage the viewer retries with a capped delay and shows a countdown. Close cancels reconnection. If a paired service fails independently, use **Try again** in Mac companion. Audio and microphone sharing require a deliberate restart. VoiceOver announces a lost connection, the return of the picture and a Mac that could not be verified.

After a failed connection, **Prepare report…** says in one sentence which step failed and lists every line of a report. Turn off the lines you don’t want to share. Nothing is sent until you copy or share it. Mac names, addresses, file names and typed text are never included. The last failure stays under **Support report** in Settings until you clear it.

## Control sharing from the Mac

These controls are in the FastPort Host menu.

| Control | What it does |
| --- | --- |
| **Stop sharing** | Ends the stream after 30 minutes, 1, 2 or 4 hours. The paired viewer is warned 5 minutes and 1 minute before. **Extend by 30 minutes** needs Touch ID or the Mac password. Someone who already controls the Mac can still start a new period. This doesn’t keep the Mac awake. |
| **Sharing now** | Shows the screen, audio, microphone, clipboard, temporary display, screen covers, file transfers in either direction and shared jobs as they become active. Use the button beside an item to stop it. **Last session** then shows what ended and anything to check. |
| **Files from viewer** | **Choose folder…** approves the one folder that **Save to Mac** can write to. |
| **Let the viewer request files selected in Finder** | Allows **Get file from Mac**. macOS asks you separately to let FastPort Host control Finder. |
| **Share a job’s output…** | Shares one file for 1, 8 or 24 hours, with an optional window that the viewer can bring forward. Your script can report the end with `open "fastport-host://job/finished"` or `open "fastport-host://job/failed"`. |
| **Let paired viewers search app menus** | Sends matching menu titles, which can include names of recent documents, windows and bookmarks. |
| **Let paired viewers list nearby controls** | Sends the names and positions of up to nine controls near a tap. |
| **Let a paired viewer darken these screens** | Allows the black covers. **Restore screens** removes them. |
| **Lock and sleep** | Enable each action separately. A paired viewer can then tap the connection status and choose **Lock Mac** or **Sleep Mac**. Locking requires Accessibility permission. |
| **Lost a device?** | Stops the stream, turns off paired access and deletes the pairing key. Every device must pair again. |

The controls from **Files from viewer** to **Lock and sleep** appear only after you pair a viewer. Each starts off.

**Lock requested** means FastPort asked macOS to lock. Check the Mac before you leave. FastPort cannot confirm the result or unlock the Mac. Sleep ends the stream and FastPort cannot wake the Mac. Screen covers offer no lock. Anyone at the Mac can remove them.

**Lost a device?** does not block an unpaired device that can still reach the Mac. If you turn **Stream** on again, that device may be able to connect. Keep Stream off, or change your Wi-Fi or VPN access first. Files and text already copied to the lost device stay there. Use Find My to lock or erase it.
