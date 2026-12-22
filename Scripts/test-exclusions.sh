#!/bin/bash
# FastPort never asks for, stores or autofills a Mac login password (B09).
# Fails if product sources gain a password API outside the pairing code field.
set -euo pipefail
cd "$(dirname "$0")/.."

# Prints each offending line. Succeeds only when there are none.
clean() {
    local found
    found=$(grep -rnE --include='*.swift' \
        'kSecClassInternetPassword|SecureField\(|[cC]ontentType\(\.(password|newPassword)|kSecAttrService as String: ' "$1" |
        grep -vE 'iOS/MacPairingView\.swift:[0-9]+: +SecureField\("Pairing code", text: \$code\)' |
        grep -vE 'Shared/CompanionLink\.swift:[0-9]+: +kSecAttrService as String: "com\.joshiee\.fastport\.companion\.v1",' || true)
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
EOF

for folder in Shared iOS macOS Host Watch Extensions; do
    clean "$folder" || { echo "A password API appeared in $folder. See docs/specs/B09.md." >&2; exit 1; }
done
echo "No Mac password storage or entry ($index guard patterns verified)"
