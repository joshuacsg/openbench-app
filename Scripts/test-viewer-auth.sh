#!/bin/bash
# Run the shipping viewer transport and engine control against a real engine.
# HARNESS names the harness build of the patched engine, which records input
# instead of posting it and streams a drawn picture instead of the screen.
# Scripts/build-patched-engine.sh makes one.
set -euo pipefail
cd "$(dirname "$0")/.."
engine="${HARNESS:-build/patched-engine/flux/target/harness/debug/flux-host}"
if [[ ! -x "$engine" ]]; then
    echo 'Set HARNESS to a harness build of the patched engine.' >&2
    exit 2
fi
# Any other build would capture the screen and take over the pointer.
grep -aq 'harness ' "$engine" || { echo "$engine is not a harness build." >&2; exit 2; }
work=$(mktemp -d "${TMPDIR:-/tmp}/fastport-auth.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
# Same-file access, to deliver a forged answer.
cat Shared/StreamSession.swift Tests/ViewerAuthTests.swift > "$work/Session.swift"
swiftc -swift-version 5 -target "$(uname -m)-apple-macosx14.0" -parse-as-library \
    -module-cache-path "$work/cache" "$work/Session.swift" Host/EngineControl.swift iOS/ViewerPairings.swift \
    Shared/{ViewerAuth,HostIdentity,ConnectionRoute,PictureFreshness,CompanionLink,InputManager,ClipboardBlobSender,VideoDecoder,FrameReassembler,CertificateStore,Views/TrustPromptView}.swift \
    -o "$work/auth"
"$work/auth" "$engine" "$work"
