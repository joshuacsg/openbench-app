#!/bin/bash
# Pair this checkout's companion with the one shipped in build 29, both ways,
# in separate processes over loopback TLS. Needs that commit in the local clone.
# With a commit as argument, use its host against the build 29 viewer instead.
set -euo pipefail
cd "$(dirname "$0")/.."
old=2a3b1834cb48a14ec46f80e76816d2b1ab35216b
if ! git cat-file -e "$old^{commit}" 2>/dev/null; then
    echo "SKIP CompanionCompat: commit $old is not in this clone."
    exit 0
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/openbench-compat.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
export TMPDIR="$work"

files=(Host/HostCompanion.swift iOS/ViewerCompanion.swift iOS/CommandPalette.swift
       iOS/ViewerAudio.swift Shared/CompanionLink.swift Tests/CompanionSessionTests.swift)
# Sources the session needs that are newer than build 29.
newer=(Shared/HostIdentity.swift Shared/ScreenCoverMessage.swift Shared/MicrophoneSetupMessage.swift
       iOS/AudioDesk.swift iOS/ScreenCoverControl.swift iOS/MicrophoneSetupNote.swift
       Host/ScreenCover.swift Host/ScreenCoverFeature.swift Host/MicrophoneSetup.swift)
snapshot() { # commit folder
    mkdir -p "$2"
    local present=("${files[@]}")
    local file
    for file in "${newer[@]}"; do
        if git cat-file -e "$1:$file" 2>/dev/null; then present+=("$file"); fi
    done
    git archive "$1" "${present[@]}" | tar -x -C "$2"
}
build() { # source-root output [flags]
    local root=$1 out=$2
    shift 2
    local source="$out.swift"
    {
        echo 'import Combine'
        sed -e '/^import AppKit$/d' -e '/^import ApplicationServices$/d' \
            -e 's/on: CompanionLink.port/on: .any/' "$root/Host/HostCompanion.swift"
        echo
        sed -e 's/^#if os(iOS)$/#if COMPANION_SESSION_TEST/' -e '/^import SwiftUI$/d' \
            -e 's/port: CompanionLink.port/port: Loopback.port/' "$root/iOS/ViewerCompanion.swift"
        echo
    } | sed -e 's/CompanionKey/MemoryKey/g' -e 's/UserDefaults/MemoryDefaults/g' \
            -e 's/CompanionLink.parameters/Loopback.parameters/g' > "$source"
    # Each version brings its own fakes, everything above its private test code.
    sed '/^private extension HostCompanion {$/,$d' "$root/Tests/CompanionSessionTests.swift" >> "$source"
    cat Tests/CompanionCompat.swift >> "$source"
    local shared=("$root/Shared/CompanionLink.swift")
    local file
    for file in "${newer[@]}"; do
        if [[ -f "$root/$file" ]]; then shared+=("$root/$file"); fi
    done
    swiftc -swift-version 5 -suppress-warnings -target "$(uname -m)-apple-macosx14.0" \
        -module-cache-path "$work/cache" -parse-as-library -D COMPANION_SESSION_TEST "$@" \
        "${shared[@]}" "$root/iOS/CommandPalette.swift" "$root/iOS/ViewerAudio.swift" "$source" -o "$out"
}
meet() { # label host viewer expected-host expected-viewer
    local folder="$work/run-$RANDOM" result=0
    mkdir "$folder"
    "$2" host "$folder" > "$folder/host.log" 2>&1 &
    local pid=$!
    "$3" viewer "$folder" > "$folder/viewer.log" 2>&1 || result=1
    : > "$folder/finished"
    wait $pid || result=1
    local mac phone
    mac=$(tail -1 "$folder/host.log") phone=$(tail -1 "$folder/viewer.log")
    echo "$1: Mac $mac, viewer $phone"
    [[ $result == 0 && "$mac" =~ ^$4$ && "$phone" =~ ^$5$ ]] || { echo "FAILED $1" >&2; return 1; }
}

snapshot "$old" "$work/old"
build "$work/old" "$work/build29"
quiet='attaches=0 pushes=0 received=0' silent='pushed=0 accepted=false'
if [[ $# -gt 0 ]]; then
    snapshot "$1" "$work/other"
    build "$work/other" "$work/other-build" -D FEATURES
    meet "$1 Mac, build 29 viewer" "$work/other-build" "$work/build29" "$quiet" "$silent"
    exit
fi
build . "$work/current" -D FEATURES
meet "Build 29 Mac, build 29 viewer" "$work/build29" "$work/build29" "$quiet" "$silent"
meet "Current Mac, build 29 viewer" "$work/current" "$work/build29" "$quiet" "$silent"
meet "Build 29 Mac, current viewer" "$work/build29" "$work/current" "$quiet" "$silent"
meet "Current Mac, current viewer" "$work/current" "$work/current" \
    'attaches=5 pushes=[1-9][0-9]* received=1' 'pushed=[1-9][0-9]* accepted=true'
echo "Companion versions interoperate through attach, retry, pause, reconnect and restart"
