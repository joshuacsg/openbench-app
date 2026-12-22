#!/bin/bash
# Build the driver into a package. Nothing is installed and no password is asked.
#   Microphone/package.sh FRESH_OUTPUT_FOLDER
#
# DRIVER_IDENTITY     "Developer ID Application: …", signs the driver
# INSTALLER_IDENTITY  "Developer ID Installer: …", signs the package
# Without them the package is for inspection only. FastPort Host won't open it.
set -euo pipefail
[[ $# == 1 && -n $1 ]] || { sed -n '2,7s/^# \{0,1\}//p' "$0" >&2; exit 2; }
[[ -z "${INSTALLER_IDENTITY:-}" || -n "${DRIVER_IDENTITY:-}" ]] || {
    echo "Set DRIVER_IDENTITY too. A signed package around an unsigned driver can't be notarized." >&2
    exit 2
}
mkdir -p "$1"
out=$(cd "$1" && pwd)
cd "$(dirname "$0")"
identifier=com.joshiee.fastport.microphone.pkg
version=$(plutil -extract CFBundleShortVersionString raw -o - Info.plist)
package="$out/FastPortMicrophone-$version.pkg"
[[ ! -e "$package" ]] || { echo "Choose a fresh output folder. $package already exists." >&2; exit 1; }

work=$(mktemp -d "${TMPDIR:-/tmp}/fastport-package.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir "$work/root"
./build.sh "$work/root" > /dev/null
driver="$work/root/FastPortMicrophone.driver"
[[ -z "${DRIVER_IDENTITY:-}" ]] ||
    codesign --force --options runtime --timestamp --sign "$DRIVER_IDENTITY" "$driver"
# Same files in, same payload out.
find "$driver" -exec touch -h -t 202001010000 {} +
chmod -R u=rwX,go=rX "$driver"

# A relocatable bundle would follow a copy found elsewhere on the disk.
cat > "$work/components.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<array>
    <dict>
        <key>RootRelativeBundlePath</key><string>FastPortMicrophone.driver</string>
        <key>BundleIsRelocatable</key><false/>
        <key>BundleIsVersionChecked</key><false/>
        <key>BundleHasStrictIdentifier</key><true/>
        <key>BundleOverwriteAction</key><string>upgrade</string>
    </dict>
</array>
</plist>
PLIST
pkgbuild --quiet --root "$work/root" --component-plist "$work/components.plist" \
    --install-location /Library/Audio/Plug-Ins/HAL --ownership recommended \
    --identifier "$identifier" --version "$version" "$work/driver.pkg"

cat > "$work/distribution.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>FastPort Microphone</title>
    <options customize="never" require-scripts="false" hostArchitectures="arm64,x86_64"/>
    <domains enable_localSystem="true" enable_anywhere="false" enable_currentUserHome="false"/>
    <volume-check><allowed-os-versions><os-version min="14.0"/></allowed-os-versions></volume-check>
    <choices-outline><line choice="driver"/></choices-outline>
    <choice id="driver" title="FastPort Microphone"><pkg-ref id="$identifier"/></choice>
    <pkg-ref id="$identifier" version="$version" onConclusion="RequireRestart">driver.pkg</pkg-ref>
</installer-gui-script>
XML
sign=()
[[ -z "${INSTALLER_IDENTITY:-}" ]] || sign=(--timestamp --sign "$INSTALLER_IDENTITY")
productbuild --quiet --distribution "$work/distribution.xml" --package-path "$work" \
    ${sign[@]+"${sign[@]}"} "$package"
echo "$package"
