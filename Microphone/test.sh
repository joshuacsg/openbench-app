#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/fastport-mic.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
export TMPDIR="$tmp"
./build.sh "$tmp"
flags=(-std=c11 -Wall -Wextra -Werror -mmacosx-version-min=14.0 -framework CoreFoundation)
xcrun --sdk macosx clang "${flags[@]}" Tests/Bundle.c -o "$tmp/bundle"
"$tmp/bundle" "$tmp/FastPortMicrophone.driver"
xcrun --sdk macosx clang "${flags[@]}" -Wno-unused-parameter -framework Security \
    -fsanitize=address,undefined Tests/Audio.c -o "$tmp/audio"
"$tmp/audio"
xcrun --sdk macosx swiftc -target "$(uname -m)-apple-macos14.0" -warnings-as-errors \
    -swift-version 6 -module-cache-path "$tmp/modules" \
    ../Host/MicrophoneOutput.swift Tests/Host.swift -o "$tmp/host"
"$tmp/host"
