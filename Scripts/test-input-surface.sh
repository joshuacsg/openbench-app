#!/bin/bash
# Check the UIKit input surfaces in an iOS Simulator with synthetic touches.
#   Scripts/test-input-surface.sh [build-only APP | show APP UDID STATE PNG]
# SIMULATOR=<udid> selects a booted device. Otherwise one is created and removed.
set -euo pipefail
cd "$(dirname "$0")/.."

bundle=com.joshiee.fastport.inputsurface
build() {
    local app=$1 sources
    mkdir -p "$app"
    sources=$(python3 - <<'PY'
import importlib.util
spec = importlib.util.spec_from_file_location("files", "Scripts/project-files.py")
files = importlib.util.module_from_spec(spec)
spec.loader.exec_module(files)
table = files.membership(files.pbx("FastPort").read_text(encoding="utf-8"), "FastPort")
print("\n".join(sorted(path for path, targets in table.items() if "ios" in targets)))
PY
)
    # Only the app's entry point is replaced.
    sed 's/^@main$//' iOS/OpenBenchApp.swift > "$app/../OpenBenchApp.swift"
    # shellcheck disable=SC2046
    xcrun --sdk iphonesimulator swiftc -target "$(uname -m)-apple-ios17.0-simulator" -swift-version 5 \
        -parse-as-library -module-name InputSurface -D DEBUG \
        $(grep -v '^iOS/OpenBenchApp.swift$' <<<"$sources") Tests/InputSurface.swift "$app/../OpenBenchApp.swift" \
        -o "$app/InputSurface"
    xcrun xcstringstool compile Localizations/Localizable.xcstrings --output-directory "$app"
    cat > "$app/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$bundle</string>
<key>CFBundleExecutable</key><string>InputSurface</string>
<key>CFBundleName</key><string>InputSurface</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>MinimumOSVersion</key><string>17.0</string>
<key>UIDeviceFamily</key><array><integer>1</integer><integer>2</integer></array>
<key>UILaunchScreen</key><dict/>
<key>UIApplicationSceneManifest</key><dict><key>UIApplicationSupportsMultipleScenes</key><false/></dict>
<key>UISupportedInterfaceOrientations</key><array><string>UIInterfaceOrientationPortrait</string></array>
</dict></plist>
PLIST
}

case "${1:-check}" in
build-only) build "$2" ;;
show)
    xcrun simctl install "$3" "$2"
    xcrun simctl terminate "$3" "$bundle" 2>/dev/null || true
    xcrun simctl launch "$3" "$bundle" --show "$4" ${LANGUAGE:+-AppleLanguages "($LANGUAGE)"}
    sleep "${SETTLE:-6}"
    xcrun simctl io "$3" screenshot "$5"
    ;;
check)
    work=$(mktemp -d "${TMPDIR:-/tmp}/fastport-surface.XXXXXXXX")
    device=${SIMULATOR:-}
    created=
    cleanup() {
        if [[ -n "$created" ]]; then
            xcrun simctl shutdown "$created" 2>/dev/null || true
            xcrun simctl delete "$created" 2>/dev/null || true
        fi
        rm -rf "$work"
    }
    trap cleanup EXIT
    build "$work/InputSurface.app"
    if [[ -z "$device" ]]; then
        device=$(xcrun simctl create fp-input-surface "iPhone 17e")
        created=$device
        xcrun simctl bootstatus "$device" -b >/dev/null
    fi
    xcrun simctl install "$device" "$work/InputSurface.app"
    xcrun simctl launch --console --terminate-running-process "$device" "$bundle" --check | tee "$work/log"
    grep -q '^INPUT SURFACE OK' "$work/log"
    ;;
*) echo "Usage: $0 [build-only APP | show APP UDID STATE PNG]" >&2; exit 2 ;;
esac
