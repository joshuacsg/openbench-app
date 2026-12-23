#!/bin/bash
# The whole host identity path on loopback: a real StreamSession, both real
# companions and two flux-host echo processes. No pairing, screen or port 9003.
set -euo pipefail
cd "$(dirname "$0")/.."
flux="${FLUX_HOST:-$HOME/Documents/GitHub/flux/target/release/flux-host}"
[[ -x "$flux" ]] || { echo 'Set FLUX_HOST to a built flux-host executable.' >&2; exit 2; }
work=$(mktemp -d "${TMPDIR:-/tmp}/fastport-identity.XXXXXXXX")
servers=()
cleanup() {
    for server in ${servers[@]+"${servers[@]}"}; do
        kill "$server" 2>/dev/null || true
        wait "$server" 2>/dev/null || true
    done
    rm -rf "$work"
}
trap cleanup EXIT

# As in test-companion-session.sh: production sources with an in-memory key,
# an ephemeral loopback port, and that test's device fakes.
session="$work/Session.swift"
source Scripts/companion-fixture.sh
write_companion_fixture . "$session"
# Keep the device fakes and link observations, leaving out each feature's
# fixtures. StreamSession needs the production InputManager.
grep -Fxq '// End of shared fixtures for Scripts/test-identity-link.sh' Tests/CompanionSessionTests.swift
sed '/^\/\/ End of shared fixtures for Scripts\/test-identity-link.sh$/,$d' Tests/CompanionSessionTests.swift |
    perl -0pe 's/^\@MainActor\nfinal class InputManager \{\n.*?^\}\n//ms' >> "$session"

# Exercise the same retry paths without the full production silence interval.
grep -q 'now - last >= 8 ' Shared/StreamSession.swift
sed 's/now - last >= 8 /now - last >= 2.5 /' Shared/StreamSession.swift > "$work/Stream.swift"
build() {
    local name=$1 test=$2 stream=$3 file
    shift 3
    {
        cat "$session"
        for file in "$@"; do sed 's/CompanionKey/MemoryKey/g' "$file"; done
        cat "$test"
    } > "$work/$name.swift"
    swiftc -swift-version 5 -target "$(uname -m)-apple-macosx14.0" \
        -module-cache-path "$work/cache" -parse-as-library -D COMPANION_SESSION_TEST "$work/$name.swift" "$stream" \
        "${companion_sources[@]}" Shared/{ConnectionRoute,ViewerAuth,PictureFreshness,PairedMacs,RouteProbe}.swift \
        Shared/{InputManager,ClipboardBlobSender,VideoDecoder,FrameReassembler,CertificateStore,Views/TrustPromptView}.swift \
        -o "$work/$name"
}
build check Tests/IdentityLinkTests.swift Shared/StreamSession.swift
build routes Tests/RouteSwitchTests.swift "$work/Stream.swift" iOS/ViewerPairings.swift iOS/ViewerRoutes.swift

ports=()
for name in ours other; do
    : >"$work/$name.log"
    "$flux" serve --bind 127.0.0.1:0 --cert-out "$work/$name.pem" >"$work/$name.log" 2>&1 &
    servers+=($!)
    port=
    for _ in {1..200}; do
        port=$(awk -F: '/listening on .*127\.0\.0\.1:/ {print $NF}' "$work/$name.log")
        if [[ -n "$port" ]]; then break; fi
        sleep 0.05
    done
    [[ "$port" =~ ^[0-9]+$ ]] || { echo "Echo server did not start"; exit 1; }
    ports+=("$port")
done
"$work/check" "$work/ours.pem" "${ports[0]}" "${ports[1]}"
"$work/routes" "$work/ours.pem" "${ports[0]}" "${ports[1]}"
