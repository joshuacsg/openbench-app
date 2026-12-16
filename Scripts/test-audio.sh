#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d "${TMPDIR:-/tmp}/openbench-audio.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
mac="$(xcrun --sdk macosx --show-sdk-path)"
ios="$(xcrun --sdk iphoneos --show-sdk-path)"
for version in 5 6; do
    flags=(-warnings-as-errors -swift-version "$version" -parse-as-library)
    xcrun swiftc "${flags[@]}" -sdk "$ios" -target arm64-apple-ios17.0 \
        -emit-object iOS/ViewerAudio.swift -o "$work/viewer.o"
    xcrun swiftc "${flags[@]}" -sdk "$mac" -target "$(uname -m)-apple-macos14.0" \
        Host/MacAudioSource.swift iOS/ViewerAudio.swift Tests/AudioOffline.swift -o "$work/test"
    "$work/test"
done
