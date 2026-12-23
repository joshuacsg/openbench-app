#!/bin/bash
# FastPort never asks for, stores or autofills a Mac login password (B09).
# Only the pairing code and the two existing Keychain services are expected.
# Nothing reads a private lock flag or says that the Mac locked (B08), and no
# app code uses the lock link, which is a trial (B06).
set -euo pipefail
cd "$(dirname "$0")/.."

# Prints each offending line. Succeeds only when there are none.
clean() {
    local found
    found=$(grep -rnE --include='*.swift' \
        'kSecClassInternetPassword|SecureField\(|[cC]ontentType\(\.(password|newPassword)|kSecAttrService as String: ' "$1" |
        grep -vE 'iOS/MacPairingView\.swift:[0-9]+: +SecureField\("Pairing code", text: \$code\)' |
        grep -vE '^Shared/CompanionLink\.swift:[0-9]+: +kSecAttrService as String: "com\.joshiee\.fastport\.companion\.v1",$' |
        grep -vE '^Shared/DeviceIdentity\.swift:[0-9]+: +kSecAttrService as String: "com\.joshiee\.fastport\.device\.v1",$' || true)
    [[ -z "$found" ]] || { echo "$found"; return 1; }
}

work=$(mktemp -d "${TMPDIR:-/tmp}/openbench-exclusions.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
index=0
while read -r line; do
    index=$((index + 1))
    mkdir "$work/$index"
    echo "$line" > "$work/$index/Sample.swift"
    if clean "$work/$index" > /dev/null; then
        echo "The guard missed: $line" >&2
        exit 1
    fi
done <<'EOF'
let query = [kSecClass as String: kSecClassInternetPassword]
SecureField("Mac password", text: $password)
TextField("Password", text: $password).textContentType(.password)
kSecAttrService as String: "com.example.login",
kSecAttrService as String: "com.joshiee.fastport.device.v1",
EOF

for folder in Shared iOS macOS Host Watch Extensions; do
    clean "$folder" || { echo "A password API appeared in $folder. See docs/specs/B09.md." >&2; exit 1; }
done
echo "No Mac password storage or entry ($index guard patterns verified)"

power() {
    local found
    found=$(grep -rnE --include='*.swift' \
        'CGSSession|CGSessionCopyCurrentDictionary|com\.apple\.screenIs(Locked|Unlocked)|"Mac locked"|HostPowerListener|PowerLinkRequest|PowerLink\.' "$1" || true)
    [[ -z "$found" ]] || { echo "$found"; return 1; }
}

index=0
mkdir "$work/power"
while read -r line; do
    index=$((index + 1))
    echo "$line" > "$work/power/Sample.swift"
    if power "$work/power" > /dev/null; then
        echo "The guard missed: $line" >&2
        exit 1
    fi
done <<'EOF'
session["CGSSessionScreenIsLocked"]
Notification.Name("com.apple.screenIsLocked")
Notification.Name("com.apple.screenIsUnlocked")
let session = CGSessionCopyCurrentDictionary()
case (.requested, .lock): String(localized: "Mac locked")
let listener = HostPowerListener(runner: runner)
await PowerLinkRequest.lock(host: host, key: key)
companion.supports(PowerLink.feature)
EOF

for folder in Shared iOS macOS Host Watch Extensions; do
    power "$folder" || { echo "A lock claim or the lock trial appeared in $folder. See docs/specs/B06.md and B08.md." >&2; exit 1; }
done
if grep -nE 'CGSSession|CGSessionCopyCurrentDictionary|com\.apple\.screenIs(Locked|Unlocked)' Tests/PowerLinkTrial/*.swift; then exit 1; fi
for project in FastPort OpenBench; do
    if grep -nE '(HostPowerListener|PowerLink)\.swift' "$project.xcodeproj/project.pbxproj"; then
        echo "The lock experiment was added to $project. Keep it in Tests/PowerLinkTrial."
        exit 1
    fi
done
echo "No lock claim, and the lock trial is unused ($index guard patterns verified)"
