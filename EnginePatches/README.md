# Engine patches

FastPort Host runs `flux-host`, which lives in the separate `flux` repository.
These patches add what the app needs from it and flux doesn't have yet. They
apply in order to flux `dd000c8`.

| Patch | Adds |
| --- | --- |
| `0001-control-and-input-gate.patch` | `stream --control-stdin`, the view-only gate, release of held input |
| `0002-viewer-auth.patch` | Proof of pairing on every connection |

Build them with `Scripts/build-patched-engine.sh`. It clones flux, so the
checkout it reads from keeps its branch and any uncommitted work. **Uncommitted
changes in that checkout are not part of the result.** Nothing is installed:
the script prints the command that packages the new engine with FastPort Host.

FastPort Host works with an unpatched engine. The two switches that need a
patch are then disabled and say why.

## Control pipe

The app reads `flux-host stream --help`. `--control-stdin` means the gate is
there, and `viewer-auth` in the same help text means authentication is.

One JSON object per line on stdin. The first must arrive within 2 s, and no
port opens before it is applied:

    {"seq":7,"input":"allowed","auth":{"mode":"required","key":"<base64, 32 bytes>"}}
    {"seq":8,"input":"blocked"}
    {"seq":9,"auth":{"revoke":true}}

`auth` is optional. A mode and key are accepted in the first line only.
Answers are on stdout:

    control ack seq=7 auth=required input=allowed
    control ack seq=8 input=blocked
    control ack seq=9 auth=revoked
    control rejected input=blocked

- `input=blocked` is acknowledged after everything held down has been released.
  If that can't be confirmed there is no acknowledgement, and the app stops the
  engine.
- A malformed or unknown line, and the end of the pipe, block input. The picture
  stays on. A bad first line ends the process.

## Proof of pairing

Both ends derive `HKDF-SHA256(pairing key, info "fastport-viewer-auth-v1")`. The
app sends the engine this key, never the pairing key. It isn't in the arguments,
the environment, a file or the log.

    proof = HMAC-SHA256(key, role "|" channel "|" exporter)

`role` is `viewer` or `host`, `channel` is `pixel`, `pen` or `file`, and
`exporter` is 32 bytes of TLS keying material for that connection, label
`EXPORTER-fastport-auth-v1` with no context. A relay has a different value on
each side, and a proof can't move between channels or connections.

- Video and pen: the viewer sends `{"ViewerAuth":{"v":1,"mac":…}}` as a control
  datagram until the host answers `{"ViewerAuthResult":{"mac":…}}`.
- Attachments: `FPA1`, the version byte and the proof lead the payload.
- Without a valid proof within 2.5 s the connection is closed with code 2 and no
  text. Until then it gets no picture, display names or `Welcome`, and it does
  not count as a viewer. At most 8 connections can wait.

## Limits

- Connections are still accepted one at a time, as before, so a QUIC
  handshake that stalls or is abandoned can delay the next one by up to 10 s.
- Someone who can reach the port can occupy the 8 waiting places, 2.5 s at a time.
- Nobody outside this project has reviewed it. Don't call it safe for the public
  internet.

## Tests

`--features harness` swaps the capture and injection code for a drawn picture and
a log of what would have been injected. Shipping builds don't contain it, and the
build script checks that. The script runs only tests that leave the Mac alone:
others in flux capture the screen, move the pointer or write the pasteboard.
`Scripts/test-viewer-auth.sh` runs the app's own code against a harness build.
The test presents each decoded frame immediately with its original capture
timestamp. It waits for the viewer's picture check to allow input before
testing the host's View only switch. This covers the transport, decoder and
input gates. Display latency and physical input still need a device check.
