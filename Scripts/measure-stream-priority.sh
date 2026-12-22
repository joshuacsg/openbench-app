#!/usr/bin/env bash
# Compare Automatic, Readable text and Smoother motion (docs/specs/F17.md)
# against the real engine on a slow link.
#
# Usage: ./Scripts/measure-stream-priority.sh <new work dir>
#
# The engine is flux at dd000c8 with Tests/StreamPriorityTrial/engine.patch: the
# shipping encoder and rate control fed by a drawn page. It has no screen
# capture and discards input. The viewer is the app's own transport, decoder,
# renderer and priority control. Every socket is on 127.0.0.1. A 96 x 60 point
# window sits in the lower left corner, because only a visible picture is
# presented. It never takes focus. Results: <work dir>/<kbps>.csv
#
# Env: FLUX_ROOT  flux repo to clone from, only read (default ~/Documents/GitHub/flux)
#      ENGINE     a trial engine built earlier. Skips the clone and the build.
#      RATES      kbps (default "5000 2000"), RUNS (3), RUN_SECONDS (60)
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $# == 1 && "$1" != -* ]] || { sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
mkdir "$1"
work=$(cd "$1" && pwd)
mkdir -p "$work/home/Library/Preferences"
if [[ -z "${ENGINE:-}" ]]; then
    git clone --quiet --no-hardlinks --no-checkout "${FLUX_ROOT:-$HOME/Documents/GitHub/flux}" "$work/flux"
    git -C "$work/flux" checkout --quiet dd000c8
    git -C "$work/flux" apply "$PWD/Tests/StreamPriorityTrial/engine.patch"
    (cd "$work/flux" && CARGO_PROFILE_RELEASE_LTO=off CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 \
        cargo build --locked --offline --release -p flux-host --example priority_trial)
    ENGINE="$work/flux/target/release/examples/priority_trial"
fi
target="$(uname -m)-apple-macosx14.0"
swiftc -target "$target" -module-cache-path "$work/cache" Tests/StreamPriorityTrial/Page.swift -o "$work/page"
"$work/page" "$work/page.y"
cat Shared/StreamSession.swift Tests/StreamPriorityTrial/Viewer.swift > "$work/Session.swift"
swiftc -O -swift-version 5 -target "$target" -parse-as-library -module-cache-path "$work/cache" \
    "$work/Session.swift" iOS/StreamPriorityControl.swift \
    Shared/{StreamPriority,MetalRenderer,HostIdentity,PictureFreshness,InputManager,ClipboardBlobSender,VideoDecoder,FrameReassembler,CertificateStore,Views/TrustPromptView}.swift \
    -o "$work/viewer"
rm -rf "$work/cache"
engine=
trap '[[ -z "$engine" ]] || kill "$engine" 2>/dev/null || true' EXIT
for rate in ${RATES:-5000 2000}; do
    : > "$work/$rate.ports"
    "$ENGINE" "$work/page.y" "$rate" > "$work/$rate.ports" 2> "$work/$rate.engine.log" &
    engine=$!
    for _ in {1..300}; do grep -q ready "$work/$rate.ports" && break; sleep 0.1; done
    # A private home folder keeps the stored settings of this Mac out of it.
    CFFIXED_USER_HOME="$work/home" "$work/viewer" "$(awk '/^relay/ {print $3}' "$work/$rate.ports")" "$rate" \
        "$work/$rate.csv" "${RUN_SECONDS:-60}" "${RUNS:-3}" > "$work/$rate.viewer.log" 2>&1
    kill "$engine"; wait "$engine" 2>/dev/null || true
    engine=
    cat "$work/$rate.csv"
    echo "Engine resolution steps at $rate kbps: $(grep -c 'resolution step' "$work/$rate.engine.log" || true)"
done
