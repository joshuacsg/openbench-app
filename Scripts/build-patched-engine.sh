#!/usr/bin/env bash
# Build flux-host with the patches in EnginePatches/.
#
# Usage: ./Scripts/build-patched-engine.sh [--skip-tests] [work-dir]
#
# Clones flux into work-dir (default: build/patched-engine/flux), checks out the
# commit the patches were made for, applies them, runs their tests and makes a
# release build. The flux checkout it clones from is only read. Nothing is
# installed and no running engine is touched.
#
# The tests capture no screen, post no input and leave the pasteboard alone.
# Other tests in flux do all three, so don't widen the list below on a Mac
# someone is using.
#
# Env overrides:
#   FLUX_ROOT   flux repo to clone from (default: ../flux, else ~/Documents/GitHub/flux)
#   CARGO_NET   set to 1 to let cargo download crates (default: offline)

set -euo pipefail

BASE=dd000c8
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TESTS=1
WORK="$REPO_ROOT/build/patched-engine/flux"
for arg in "$@"; do
  case "$arg" in
    --skip-tests) TESTS=0 ;;
    -h|--help) sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "unknown flag: $arg (try --help)" >&2; exit 2 ;;
    *) WORK="$arg" ;;
  esac
done
if [[ -z "${FLUX_ROOT:-}" ]]; then
  FLUX_ROOT="$REPO_ROOT/../flux"
  [[ -d "$FLUX_ROOT" ]] || FLUX_ROOT="$HOME/Documents/GitHub/flux"
fi
FLUX_ROOT="$(cd "$FLUX_ROOT" && pwd)"
if [[ -e "$WORK" ]]; then
  echo "$WORK already exists. Remove it or name another directory." >&2
  exit 1
fi

echo "→ cloning $FLUX_ROOT at $BASE..."
mkdir -p "$(dirname "$WORK")"
git clone --quiet --no-hardlinks --no-checkout "$FLUX_ROOT" "$WORK"
cd "$WORK"
git checkout --quiet -b fastport/host-control "$BASE"
git -c user.name=fastport -c user.email=fastport@localhost \
  am --quiet "$REPO_ROOT"/EnginePatches/*.patch
git log --oneline "$BASE..HEAD"

cargo=(--locked)
[[ "${CARGO_NET:-0}" == 1 ]] || cargo+=(--offline)

# Test builds stay apart from the engine that ships. The harness records input
# instead of posting it and streams a drawn picture instead of the screen.
harness="$WORK/target/harness"
if [[ "$TESTS" == 1 ]]; then
  echo "→ tests..."
  # cidre 0.15 aborts on an unlisted OSStatus when these are on.
  export CARGO_PROFILE_DEV_DEBUG_ASSERTIONS=false
  export CARGO_PROFILE_DEV_DEBUG=0 CARGO_INCREMENTAL=0
  test=(cargo test "${cargo[@]}" --target-dir "$harness")
  "${test[@]}" -p flux-protocol
  "${test[@]}" -p flux-input --lib gate
  "${test[@]}" -p flux-host --bin flux-host
  "${test[@]}" -p flux-host --features harness --test control --test auth
  grep -aq 'harness ' "$harness/debug/flux-host" || {
    echo "The check for test-only code no longer recognizes it." >&2; exit 1; }
fi

echo "→ release build..."
cargo build "${cargo[@]}" --release -p flux-host
engine="$WORK/target/release/flux-host"
help="$("$engine" stream --help)"
[[ "$help" == *--control-stdin* && "$help" == *viewer-auth* ]] || {
  echo "The engine doesn't report the features FastPort Host looks for." >&2; exit 1; }
if grep -aq 'harness ' "$engine"; then
  echo "The release build contains test-only code." >&2; exit 1
fi

echo
echo "Built $engine"
[[ "$TESTS" == 0 ]] || echo "Test it with the viewer: HARNESS=\"$harness/debug/flux-host\" ./Scripts/test-viewer-auth.sh"
echo "Package it with FastPort Host:"
echo "  FLUX_ROOT=\"$WORK\" ./Scripts/build-host-dmg.sh"
