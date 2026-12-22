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
    if [[ -n "${server:-}" ]]; then
        kill "$server" 2>/dev/null || true
        wait "$server" 2>/dev/null || true
    fi
    rm -rf "$work"
}
trap cleanup EXIT
swiftc -swift-version 5 -target "$(uname -m)-apple-macosx14.0" -parse-as-library \
    Tests/StreamIdentity.swift Shared/{CompanionLink,PictureFreshness,StreamSession,InputManager,ClipboardBlobSender,VideoDecoder,FrameReassembler,CertificateStore,Views/TrustPromptView}.swift \
    -o "$work/identity"
# The benchmark echo command has no display or input hooks. Bind only to loopback.
"$flux" serve --bind 127.0.0.1:0 --cert-out "$work/echo.pem" >"$work/echo.log" 2>&1 &
server=$!
for _ in {1..100}; do
    port=$(awk -F: '/listening on .*127\.0\.0\.1:/ {print $NF}' "$work/echo.log")
    if [[ -n "$port" ]]; then break; fi
    sleep 0.05
done
[[ "$port" =~ ^[0-9]+$ ]] || { echo "Echo server did not start"; exit 1; }
"$work/identity" "$port" "$work/echo.pem"
