#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
flux="${FLUX_HOST:-$HOME/Documents/GitHub/flux/target/release/flux-host}"
if [[ ! -x "$flux" ]]; then
    echo 'Set FLUX_HOST to a built flux-host executable.' >&2
    exit 2
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/fastport-echo.XXXXXXXX")
cleanup() {
    for server in ${servers[@]+"${servers[@]}"}; do
        kill "$server" 2>/dev/null || true
        wait "$server" 2>/dev/null || true
    done
    rm -rf "$work"
}
servers=()
trap cleanup EXIT
cat Shared/StreamSession.swift Tests/StreamIdentity.swift > "$work/Session.swift"
swiftc -swift-version 5 -target "$(uname -m)-apple-macosx14.0" -parse-as-library \
    "$work/Session.swift" Shared/{CompanionLink,HostIdentity,ConnectionRoute,ViewerAuth,PictureFreshness,InputManager,ClipboardBlobSender,VideoDecoder,FrameReassembler,CertificateStore,Views/TrustPromptView}.swift \
    -o "$work/identity"
# The benchmark echo command has no display or input hooks. Bind only to loopback.
# The second process stands in for another Mac: same engine, own certificate.
ports=()
for name in echo other; do
    : >"$work/$name.log" # awk may read it before the server starts.
    "$flux" serve --bind 127.0.0.1:0 --cert-out "$work/$name.pem" >"$work/$name.log" 2>&1 &
    servers+=($!)
    for _ in {1..100}; do
        port=$(awk -F: '/listening on .*127\.0\.0\.1:/ {print $NF}' "$work/$name.log")
        if [[ -n "$port" ]]; then break; fi
        sleep 0.05
    done
    [[ "$port" =~ ^[0-9]+$ ]] || { echo "Echo server did not start"; exit 1; }
    ports+=("$port")
done
"$work/identity" "${ports[0]}" "$work/echo.pem" "${ports[1]}" "$work/other.pem"
