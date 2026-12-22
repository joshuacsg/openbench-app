#!/bin/bash
# Build the package twice in a temporary folder and inspect it. Never installs.
set -euo pipefail
cd "$(dirname "$0")"
work=$(mktemp -d "${TMPDIR:-/tmp}/fastport-package-test.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
export TMPDIR="$work"
unset DRIVER_IDENTITY INSTALLER_IDENTITY
fail() { echo "Package check failed: $*" >&2; exit 1; }

first=$(./package.sh "$work/one")
second=$(./package.sh "$work/two")
if ./package.sh "$work/one" 2> /dev/null; then fail "replaced an existing package"; fi
if ./package.sh 2> /dev/null; then fail "accepted no output folder"; fi
if INSTALLER_IDENTITY=x ./package.sh "$work/three" 2> /dev/null; then fail "signed around an unsigned driver"; fi

# Only the driver, and nothing outside it. macOS tags new files with
# com.apple.provenance, which pkgbuild carries as "._" companions.
pkgutil --payload-files "$first" > "$work/listed"
grep -v '/\._' "$work/listed" | sort > "$work/files"
grep '/\._' "$work/listed" | sed 's|/\._|/|' | sort | comm -13 "$work/files" - > "$work/strays" || true
[[ ! -s "$work/strays" ]] || fail "stray metadata: $(cat "$work/strays")"
printf '%s\n' . ./FastPortMicrophone.driver ./FastPortMicrophone.driver/Contents \
    ./FastPortMicrophone.driver/Contents/Info.plist ./FastPortMicrophone.driver/Contents/MacOS \
    ./FastPortMicrophone.driver/Contents/MacOS/FastPortMicrophone | sort > "$work/expected"
diff "$work/expected" "$work/files" || fail "unexpected payload"

pkgutil --expand-full "$first" "$work/expanded"
pkgutil --expand-full "$second" "$work/again"
component="$work/expanded/driver.pkg"
if xattr -r "$component/Payload" | grep -v ': com.apple.provenance$'; then fail "unexpected file metadata"; fi
info="$component/PackageInfo"
[[ $(xmllint --xpath 'string(/pkg-info/@install-location)' "$info") == /Library/Audio/Plug-Ins/HAL ]] || fail "install location"
[[ $(xmllint --xpath 'string(/pkg-info/@auth)' "$info") == root ]] || fail "does not ask for an administrator"
[[ $(xmllint --xpath 'count(/pkg-info/relocate/bundle)' "$info") == 0 ]] || fail "driver is relocatable"
[[ $(xmllint --xpath 'count(//scripts)' "$info") == 0 ]] || fail "component declares scripts"
[[ -z $(find "$work/expanded" -iname 'Scripts' -o -iname '*install*' -o -iname 'Plugins') ]] || fail "contains scripts or plug-ins"
distribution="$work/expanded/Distribution"
[[ $(xmllint --xpath 'count(//script | //installation-check | //volume-check/@script)' "$distribution") == 0 ]] || fail "distribution runs script"
[[ $(xmllint --xpath 'string(//pkg-ref/@onConclusion)' "$distribution") == RequireRestart ]] || fail "restart is not announced"
[[ $(xmllint --xpath 'string(//domains/@enable_currentUserHome)' "$distribution") == false ]] || fail "allows a per-user install"

# Owned by root:wheel (0/0), and only root may write.
lsbom -p fUGm "$component/Bom" > "$work/bom"
[[ $(wc -l < "$work/bom") -eq $(wc -l < "$work/listed") ]] || fail "bill of materials"
while IFS=$'\t' read -r path user group mode; do
    [[ $user == root && $group == wheel ]] || fail "$path belongs to $user:$group"
    (( (8#$mode & 8#22) == 0 )) || fail "$path is writable by others ($mode)"
done < "$work/bom"

# The packaged driver is the one build.sh makes, and packaging is repeatable.
./build.sh "$work/plain" > /dev/null
diff -r "$work/plain/FastPortMicrophone.driver" "$component/Payload/FastPortMicrophone.driver" || fail "driver differs from the build"
diff -r "$component/Payload" "$work/again/driver.pkg/Payload" || fail "two builds differ"
lipo "$component/Payload/FastPortMicrophone.driver/Contents/MacOS/FastPortMicrophone" -verify_arch arm64 x86_64 || fail "not universal"
if pkgutil --check-signature "$first" > "$work/signature"; then fail "unsigned package reported as signed"; fi
grep -q "Status: no signature" "$work/signature" || fail "signature status"
echo "Microphone package passed (payload, root ownership, no scripts, restart, repeatable, unsigned)"
