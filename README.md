# OpenBench App

FastPort is the native Apple viewer and Mac menu bar host for [OpenBench](https://github.com/joshuacsg/openbench), built on [flux](https://github.com/joshuacsg/flux).

[Illustrated viewer guide](docs/viewer-guide.md) · [Product backlog](docs/fastport-product-backlog.md) · [Specs and status](docs/specs/README.md) · [Nimvo feature reference and implementation map](docs/nimvo-reference.md) · [Verification and device checklist](docs/viewer-verification.md)

## Build

Open `FastPort.xcodeproj` in Xcode. Both checked-in projects build the same Apple sources. Choose the matching scheme and a destination with the required platform installed.

| FastPort scheme | OpenBench scheme | Target |
| --- | --- | --- |
| `FastPort` | `OpenBench` | iOS and iPadOS 17+ viewer, including WidgetKit and the watchOS 10+ companion |
| `FastPort Host` | `OpenBench Host` | macOS 14+ menu bar host |
| `FastPort Viewer` | `OpenBench Viewer` | macOS 14+ desktop viewer |

- Use Xcode with the iOS, watchOS and macOS SDKs. Install the corresponding simulator runtimes for simulator builds. The embedded Watch app makes the watchOS platform relevant to the iPhone scheme.
- The viewer builds directly from Swift sources. The optional `Scripts/build-xcframework.sh` workflow is independent of these targets.
- Running the host requires a compatible `flux-host` executable. The host looks inside its app, alongside the app, under `~/Documents/GitHub/flux/target/{release,debug}` and in `/usr/local/bin` or `/opt/homebrew/bin`. The separate [microphone driver](Microphone/README.md) is optional.
- Keep file membership in sync across both Xcode projects. The checked-in `project.yml` predates these targets. Regenerating from it would discard project changes.

## Architecture

| Connection | Purpose |
| --- | --- |
| Bonjour `_flux._udp.` | Discover hosts. The viewer can also connect to saved addresses and private VPN endpoints. |
| QUIC over UDP 9000 by default | The host subprocess captures and encodes the screen. Swift reassembles HEVC frames, decodes them with VideoToolbox and renders them with Metal. Control datagrams carry input, feedback and display selection. |
| QUIC over UDP 9001 by default | Pen samples travel independently of video. Reviewed attachments use separate reliable streams on this port. |
| Optional TLS over TCP 9003 | A paired viewer can request commands, focus information, temporary displays, reviewed typing, clipboard text and audio. File transfer, app menu search and nearby controls also need the owner’s permission in the host menu. The host checks attachment to the current streaming process. |

**Development transport.** The base QUIC client accepts self-signed peers. On iPhone and iPad, an address with a pairing must then prove itself: the paired link confirms the certificate on the video connection before the picture is shown or any input is sent. Other addresses, and the macOS viewer, are not verified. The Mac does not verify the viewer in either case, so use a trusted network or private VPN. Viewer protection only controls local access to the mobile app.

## Verify

```sh
Scripts/test-offline.sh
Scripts/test-builds.sh Debug
Scripts/test-builds.sh Release
```

The offline runner uses synthetic fixtures and local loopback. Set `FLUX_HOST` to a compatible executable to include the optional QUIC identity check. The build script compiles both projects without signing and validates embedded products, localized strings, permission descriptions, shortcuts and alternate icons.

## Source map

| Directory | Contents |
| --- | --- |
| `Shared/` | Stream and companion protocols, decoder, input, discovery and shared SwiftUI views |
| `iOS/` and `macOS/` | Platform-specific viewers and input |
| `Host/` | Mac process lifecycle, companion services, menu actions, displays and audio |
| `Extensions/` and `Watch/` | Widgets, Control Center entry, watchOS app and WatchConnectivity protocol |
| `Localizations/` | [String catalogs and coverage checks](Localizations/README.md) |
| `Microphone/` | Optional Core Audio HAL input plug-in and isolated test harness |
| `Scripts/` and `Tests/` | Build tooling, fixtures and verification |

## License

MIT
