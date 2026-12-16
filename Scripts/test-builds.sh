#!/bin/bash
# Check both hand-maintained projects from clean DerivedData without signing,
# running an app, installing a driver or packaging a release.
set -euo pipefail
cd "$(dirname "$0")/.."

config=${1:-Release}
case "$config" in
    Release) mobile="generic/platform=iOS"; suffix=iphoneos ;;
    Debug) mobile="generic/platform=iOS Simulator"; suffix=iphonesimulator ;;
    *) echo "Usage: Scripts/test-builds.sh [Release|Debug]" >&2; exit 2 ;;
esac
work=$(mktemp -d "${TMPDIR:-/tmp}/openbench-builds.XXXXXXXX")
trap 'rm -rf "$work"' EXIT

for project in FastPort OpenBench; do
    derived="$work/$project"
    for scheme in "$project" "$project Host" "$project Viewer"; do
        if [[ $project == "$scheme" ]]; then
            destination=$mobile
        else
            destination="generic/platform=macOS"
        fi
        echo "==> $scheme ($config, $destination)"
        xcodebuild -quiet -project "$project.xcodeproj" -scheme "$scheme" \
            -destination "$destination" -configuration "$config" -derivedDataPath "$derived" \
            CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES SWIFT_EMIT_LOC_STRINGS=YES build
    done

    products="$derived/Build/Products"
    ios="$products/$config-$suffix/$project.app"
    mac="$products/$config/$project"
    Scripts/test-localizations.py --app "$ios" --host "$mac Host.app" \
        --extracted "$derived/Build/Intermediates.noindex"
    python3 - "$ios" "$mac Host.app" "$mac Viewer.app" <<'PY'
import plistlib
import sys
from pathlib import Path

def read_bundle(base):
    data = plistlib.loads((base / "Info.plist").read_bytes())
    resources = base / "Resources" if base.name == "Contents" else base
    for language in "en es de fr hi it ja pt-BR zh-Hans".split():
        table = resources / f"{language}.lproj/Localizable.strings"
        if not table.is_file() or not table.stat().st_size:
            raise ValueError(f"Missing bundled strings at {table}")
    return data

phone, host, viewer = map(Path, sys.argv[1:])
app = read_bundle(phone)
watch = read_bundle(phone / "Watch/ViewerWatch.app")
widget = read_bundle(phone / "PlugIns/ViewerWidgets.appex")
read_bundle(host / "Contents")
read_bundle(viewer / "Contents")
identifier = app["CFBundleIdentifier"]
if watch["WKCompanionAppBundleIdentifier"] != identifier:
    raise ValueError("Watch app targets the wrong phone bundle")
if widget["NSExtension"]["NSExtensionPointIdentifier"] != "com.apple.widgetkit-extension":
    raise ValueError("Missing WidgetKit extension")
for child in (watch, widget):
    if not child["CFBundleIdentifier"].startswith(identifier + "."):
        raise ValueError("Embedded bundle ID does not match parent")
    for key in ("CFBundleVersion", "CFBundleShortVersionString"):
        if child[key] != app[key]:
            raise ValueError(f"Mismatched {key} for {child['CFBundleIdentifier']}")
for key in ("CFBundleIcons", "CFBundleIcons~ipad"):
    if not {"Midnight", "Sunrise"} <= set(app[key]["CFBundleAlternateIcons"]):
        raise ValueError(f"Missing alternate icons under {key}")
print(f"{phone.name} extensions, bundle versions, icons and five localization sets verified")
PY
done
echo "Both projects passed $config build checks."
