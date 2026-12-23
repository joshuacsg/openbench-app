#!/bin/bash
# The real iOS app in a simulator, paired with a demo Mac on this machine.
#
#   Scripts/simulator-rig.sh build [engine|app|driver|mac]...   (default: all)
#   Scripts/simulator-rig.sh up "iPhone 17"      start everything on that device type
#   Scripts/simulator-rig.sh up "iPhone 17" "iPad (A16)"  with a guest, a second viewer
#   Scripts/simulator-rig.py walk Tests/Simulator/walks/*.walk
#   Scripts/simulator-rig.sh renew [app|mac|driver]  use a new build in the running rig
#   Scripts/simulator-rig.sh down                stop, and delete the simulator
#
# The demo Mac is the production companion with fakes for the screen, sound,
# pointer, keyboard, clipboard, lock and sleep. Its engine is a harness build of
# the patched flux-host that streams drawn pictures and logs input. A copy of
# the app gets its own ports and Bonjour name, so it can't find or reach a
# FastPort Host that is running here, and the build fails if any real one is
# left. It is also signed with the App Group that B05 needs and the projects
# don't have yet. The simulators are new and are removed again. No other one is
# used.
#
# Env: RIG_HOME (default ~/Library/Caches/FastPortRig), FLUX_ROOT as in
# build-patched-engine.sh, RIG_NO_GROUP=1 to build without that App Group.
set -euo pipefail
cd "$(dirname "$0")/.."
repo=$PWD
rig="${RIG_HOME:-$HOME/Library/Caches/FastPortRig}"
mkdir -p "$rig"
engine="$rig/engine/target/harness/debug/flux-host"

build_engine() {
    if [[ ! -d "$rig/engine" ]]; then
        local flux="${FLUX_ROOT:-$repo/../flux}"
        [[ -d "$flux" ]] || flux="$HOME/Documents/GitHub/flux"
        git clone --quiet --no-hardlinks --no-checkout "$flux" "$rig/engine"
        (cd "$rig/engine"
         git checkout --quiet "$(sed -n 's/^BASE=//p' "$repo/Scripts/build-patched-engine.sh")"
         git -c user.name=fastport -c user.email=fastport@localhost am --quiet "$repo"/EnginePatches/*.patch
         git apply "$repo/Tests/Simulator/engine.patch")
    fi
    (cd "$rig/engine"
     CARGO_PROFILE_DEV_DEBUG_ASSERTIONS=false CARGO_PROFILE_DEV_DEBUG=0 CARGO_INCREMENTAL=0 \
        cargo build --offline --locked --target-dir target/harness -p flux-host --features harness)
    grep -aq 'harness ' "$engine" || { echo "$engine is not a harness build." >&2; exit 1; }
}

build_app() {
    # Only changed files are written, so a second build is incremental.
    python3 - "$repo" "$rig/app" <<'PY'
import pathlib, re, subprocess, sys
repo, copy = map(pathlib.Path, sys.argv[1:])
names = subprocess.run(["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"],
                       cwd=repo, capture_output=True, check=True).stdout.decode().split("\0")
wanted = [n for n in names if re.match(r"(Shared|iOS|Extensions|Watch|Localizations|FastPort\.xcodeproj|macOS|Host)/", n)
          and (repo / n).is_file()]
port = re.compile(rb"(?<![\w.-])(900[013])(?![\w-])")
for name in wanted:
    data = (repo / name).read_bytes()
    if not name.startswith("Host/") and re.search(r"\.(swift|plist|xcstrings|strings)$", name):
        data = port.sub(rb"1\1", data).replace(b"_flux._udp", b"_fluxrig._udp")
    if name == "iOS/MacPairingView.swift":
        rule = b"bytes[0] > 0, bytes[0] != 127, bytes[0] < 224"
        if rule not in data: sys.exit("The pairing address check has changed.")
        data = data.replace(rule, b"bytes[0] > 0, bytes[0] < 224")
    target = copy / name
    if not target.is_file() or target.read_bytes() != data:
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(data)
for old in copy.rglob("*"):
    if old.is_file() and str(old.relative_to(copy)) not in wanted: old.unlink()
# The app must not be able to reach a real host from here.
left = [f"{p.relative_to(copy)}" for p in copy.rglob("*") if p.is_file() and not str(p.relative_to(copy)).startswith("Host/")
        and p.suffix in (".swift", ".plist", ".xcstrings", ".strings")
        and (port.search(p.read_bytes()) or b"_flux._udp" in p.read_bytes())]
if left: sys.exit("A real port or service name is left in: " + ", ".join(left))
if b"port: NWEndpoint.Port = 19003" not in (copy / "Shared/CompanionLink.swift").read_bytes():
    sys.exit("The companion port was not replaced.")
PY
    # Signed to run locally, because the pairing key needs the Keychain.
    local rights="$rig/app/Extensions/AppGroup.entitlements"
    [[ -z "${RIG_NO_GROUP:-}" ]] || rights=
    nice xcodebuild -project "$rig/app/FastPort.xcodeproj" -scheme FastPort -configuration Debug \
        -destination 'generic/platform=iOS Simulator' -derivedDataPath "$rig/derived" ARCHS=arm64 \
        CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER= CODE_SIGN_ENTITLEMENTS="$rights" build \
        > "$rig/app.log" 2>&1 || { grep -E "error:|BUILD" "$rig/app.log" | head -20; exit 1; }
}

build_driver() {
    mkdir -p "$rig/driver"
    cp Tests/Simulator/Driver.swift "$rig/driver/"
    cp Tests/Simulator/driver.yml "$rig/driver/project.yml"
    (cd "$rig/driver" && xcodegen --quiet)
    nice xcodebuild -project "$rig/driver/Driver.xcodeproj" -scheme Driver -destination 'generic/platform=iOS Simulator' \
        -derivedDataPath "$rig/driver/derived" ARCHS=arm64 CODE_SIGN_IDENTITY=- build-for-testing \
        > "$rig/driver.log" 2>&1 || { grep -E "error:|FAILED" "$rig/driver.log" | head -20; exit 1; }
}

build_mac() {
    local session="$rig/mac.swift" ax="$rig/mac-ax.swift"
    # shellcheck source=Scripts/companion-fixture.sh
    source Scripts/companion-fixture.sh
    write_companion_fixture . "$session"
    sed -i '' 's/NWListener(using: parameters, on: .any)/NWListener(using: parameters, on: 19103)/' "$session"
    grep -Fq 'on: 19103)' "$session"
    grep -Fxq '// End of shared fixtures for Scripts/test-identity-link.sh' Tests/CompanionSessionTests.swift
    sed '/^\/\/ End of shared fixtures for Scripts\/test-identity-link.sh$/,$d' Tests/CompanionSessionTests.swift |
        perl -0pe 's/\@MainActor\n(func AXIsProcessTrusted\(\) -> Bool) \{[^}]*\}/$1 { true }/' >> "$session"
    grep -Fxq 'func AXIsProcessTrusted() -> Bool { true }' "$session"
    echo '#sourceLocation(file: "Tests/Simulator/DemoMac.swift", line: 1)' >> "$session"
    cat Tests/Simulator/DemoMac.swift >> "$session"
    # The menu and Accessibility helpers, without the class that reads and
    # drives this Mac's own apps. The fake above answers in its place.
    {
        printf 'import AppKit\nimport ApplicationServices\n'
        sed -n '/^enum MacMenuPolicy/,$p' Host/MacCommands.swift
        cat <<'SWIFT'
extension MacCommands {
    enum Failure: Error { case unavailable }
    func eligible() -> (app: NSRunningApplication, bundleID: String, window: AXUIElement)? { nil }
}
SWIFT
    } > "$ax"
    nice swiftc -swift-version 5 -target "$(uname -m)-apple-macosx14.0" -module-cache-path "$rig/cache" \
        -parse-as-library -D COMPANION_SESSION_TEST "${companion_sources[@]}" \
        Shared/{FileTransfer,InputLease,SharingEndMessage,ReviewedInputWire,PendingSubmission,ClipboardUndoWire}.swift \
        Shared/{ViewerAuth,ConnectionRoute,FailureStage,RemoteCheck,PowerAction,KeyboardLayoutMap,MacPowerReading}.swift \
        Shared/{MacAccessMessages,DragCancel,DeviceIdentity,Handoff,StreamPriority}.swift \
        Host/{AudioStopFeature,FocusDisplayFeature,SharingDeadline,HostSharingDeadline,LocalOwner,InputLeaseHost}.swift \
        Host/{FileInbox,FileOutbox,FinderSelection,SharedJob,HostFileTransfers,ReviewedInput,ClipboardUndo}.swift \
        Host/{MacClipboardBridge,HostViewOnly,EngineControl,RemoteCheckDesk,PowerRunner,HostPowerActions,HostPower}.swift \
        Host/{KeyboardLayoutSource,StreamPriorityFeature,HostDragCancel,MacAccess,MenuSearch,TextSelection}.swift \
        Host/{NearbyControls,HostHandoff,SessionOwner,EngineEvents}.swift Tests/FakePowerSystem.swift Tests/Simulator/Relay.swift \
        "$ax" "$session" -o "$rig/demo-mac" 2> "$rig/mac.log" || { grep error: "$rig/mac.log" | head -30; exit 1; }
}

# One folder per simulator: the first, and its guest if there is one.
seats() {
    local seat
    for seat in "$rig/run" "$rig/run/guest"; do [[ ! -f "$seat/device" ]] || echo "$seat"; done
}

down() {
    [[ -f "$rig/run/pids" ]] && while read -r pid; do kill "$pid" 2>/dev/null || true; done < "$rig/run/pids"
    pkill -f "^$rig/demo-mac " 2>/dev/null || true
    pkill -f "^$engine stream " 2>/dev/null || true
    local seat device
    for seat in $(seats); do
        device=$(<"$seat/device")
        xcrun simctl shutdown "$device" 2>/dev/null || true
        xcrun simctl delete "$device" 2>/dev/null || true
    done
    [[ -d "$rig/run/shots" ]] && { mkdir -p "$rig/shots"; cp -R "$rig/run/shots/." "$rig/shots/"; }
    rm -rf "$rig/run"
}

start_mac() {
    pkill -f "^$rig/demo-mac " 2>/dev/null || true
    pkill -f "^$engine stream " 2>/dev/null || true
    rm -rf "$rig/run/mac" && mkdir -p "$rig/run/mac"
    nohup "$rig/demo-mac" "$rig/run/mac" "$engine" > "$rig/run/mac.log" 2>&1 < /dev/null &
    echo $! >> "$rig/run/pids"
}

start_driver() {
    local seat="$1" device; device=$(<"$seat/device")
    pkill -f "xcodebuild test-without-building .*id=$device" 2>/dev/null || true
    rm -rf "$seat/"{in,out,count,ready,result.xcresult}
    mkdir -p "$seat/"{in,out}
    TEST_RUNNER_RIG_DIR="$seat" nohup xcodebuild test-without-building \
        -xctestrun "$(ls "$rig"/driver/derived/Build/Products/*.xctestrun)" -destination "id=$device" \
        -resultBundlePath "$seat/result.xcresult" > "$seat/driver.log" 2>&1 < /dev/null &
    echo $! >> "$rig/run/pids"
    for _ in {1..600}; do
        [[ -f "$seat/ready" ]] && return
        sleep 0.2
    done
    tail -20 "$seat/driver.log"
    exit 1
}

install_app() {
    local device; device=$(<"$1/device")
    xcrun simctl install "$device" "$rig/derived/Build/Products/Debug-iphonesimulator/FastPort.app"
    for service in camera microphone photos; do xcrun simctl privacy "$device" grant "$service" com.joshiee.fastport; done
}

# As after a first download, with a Mac that has never been paired.
fresh() {
    local seat device
    for seat in $(seats); do
        device=$(<"$seat/device")
        xcrun simctl uninstall "$device" com.joshiee.fastport
        xcrun simctl keychain "$device" reset
    done
    start_mac
    for seat in $(seats); do install_app "$seat"; done
    for _ in {1..100}; do grep -q '^pairing code' "$rig/run/mac.log" 2>/dev/null && return; sleep 0.1; done
    exit 1
}

up() {
    local type="${1:-iPhone 17}" guest="${2:-}"
    down
    mkdir -p "$rig/run/"{shots,mac}
    xcrun simctl create "FastPort Rig" "$type" > "$rig/run/device"
    if [[ -n "$guest" ]]; then
        mkdir -p "$rig/run/guest"
        ln -s ../shots "$rig/run/guest/shots"
        xcrun simctl create "FastPort Rig guest" "$guest" > "$rig/run/guest/device"
    fi
    start_mac
    local seat device
    for seat in $(seats); do
        device=$(<"$seat/device")
        xcrun simctl boot "$device"
        xcrun simctl bootstatus "$device" > /dev/null
        install_app "$seat"
        start_driver "$seat"
        echo "ready: $device"
    done
}

case "${1:-}" in
    build)
        shift
        [[ $# -gt 0 ]] || set -- engine app driver mac
        for part in "$@"; do "build_$part"; echo "built $part"; done ;;
    up) up "${2:-}" "${3:-}" ;;
    renew)
        # Put a new build into the running rig.
        for part in "${@:2}"; do
            case "$part" in
                mac) start_mac ;;
                app) for seat in $(seats); do install_app "$seat"; done ;;
                driver) for seat in $(seats); do start_driver "$seat"; done ;;
                *) echo "renew app, mac or driver" >&2; exit 2 ;;
            esac
        done ;;
    fresh) fresh ;;
    down) down ;;
    *) awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit 2 ;;
esac
