#!/bin/bash
# macOS 14+, command-line Swift only. No app targets, entitlements or saved pairing.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/openbench-companion.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
export TMPDIR="$work"

# Keep both state machines in one file for private observations. Replace only
# platform imports/guard and dependency boundaries. The real link (including
# TLS, framing and timers) is a separate, unmodified compilation unit.
session="$work/Session.swift"
{
    echo 'import Combine'
    sed -e '/^import AppKit$/d' -e '/^import ApplicationServices$/d' \
        -e 's/on: CompanionLink.port/on: .any/' Host/HostCompanion.swift
    echo
    sed -e 's/^#if os(iOS)$/#if COMPANION_SESSION_TEST/' -e '/^import SwiftUI$/d' \
        -e 's/port: CompanionLink.port/port: Loopback.port/' iOS/ViewerCompanion.swift
    echo
} | sed -e 's/CompanionKey/MemoryKey/g' -e 's/UserDefaults/MemoryDefaults/g' \
        -e 's/CompanionLink.parameters/Loopback.parameters/g' > "$session"

# Fail closed if the production endpoint construction changes.
grep -Fq 'NWListener(using: parameters, on: .any)' "$session"
grep -Fq 'NWConnection(host: .init(address), port: Loopback.port,' "$session"
[[ $(grep -c 'Loopback.parameters(key: key)' "$session") == 2 ]]
if grep -En 'Companion(Link\.(port|parameters)|Key)|UserDefaults|^import (AppKit|ApplicationServices|SwiftUI)' "$session"; then
    exit 1
fi
echo '#sourceLocation(file: "Tests/CompanionSessionTests.swift", line: 1)' >> "$session"
cat Tests/CompanionSessionTests.swift Tests/CompanionFiles.swift >> "$session"
swiftc -swift-version 5 -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$work/cache" -parse-as-library -D COMPANION_SESSION_TEST \
    Shared/{CompanionLink,FileTransfer,HostIdentity,InputLease,SharingEndMessage,ScreenCoverMessage,MicrophoneSetupMessage}.swift \
    Shared/{ReviewedInputWire,PendingSubmission,ClipboardUndoWire,ViewerAuth,ConnectionRoute,FailureStage,RemoteCheck}.swift \
    iOS/{CommandPalette,ViewerAudio,WorkspaceStart,SharingEnd,FileSaver,FileFetchView,SharedJobView,MacFiles}.swift \
    iOS/{AudioDesk,ScreenCoverControl,MicrophoneSetupNote,ViewerReviewedInput,ViewerClipboardUndo,RemoteCheckModel}.swift \
    Host/{AudioStopFeature,FocusDisplayFeature,SharingDeadline,HostSharingDeadline,LocalOwner,InputLeaseHost}.swift \
    Host/{FileInbox,FileOutbox,FinderSelection,SharedJob,HostFileControls,HostJobControls}.swift \
    Host/{ScreenCover,ScreenCoverFeature,MicrophoneSetup}.swift \
    Host/{ReviewedInput,ClipboardUndo,MacClipboardBridge,HostViewOnly,EngineControl,RemoteCheckDesk}.swift \
    Shared/PowerAction.swift Host/{PowerRunner,HostPowerActions}.swift iOS/ViewerPower.swift Tests/FakePowerSystem.swift \
    "$session" -o "$work/check"
"$work/check" "$work/fixture.pem"
