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
source Scripts/companion-fixture.sh
write_companion_fixture . "$session"
echo '#sourceLocation(file: "Tests/CompanionSessionTests.swift", line: 1)' >> "$session"
cat Tests/CompanionSessionTests.swift Tests/CompanionFiles.swift >> "$session"
swiftc -swift-version 5 -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$work/cache" -parse-as-library -D COMPANION_SESSION_TEST \
    "${companion_sources[@]}" Shared/{FileTransfer,InputLease,SharingEndMessage}.swift \
    Shared/{ReviewedInputWire,PendingSubmission,ClipboardUndoWire,ViewerAuth,ConnectionRoute,FailureStage,RemoteCheck}.swift \
    iOS/{WorkspaceStart,SharingEnd,FileSaver,FileFetchView,SharedJobView,MacFiles}.swift \
    iOS/{ViewerReviewedInput,ViewerClipboardUndo,RemoteCheckModel}.swift Shared/Views/OverlaySpace.swift \
    Host/{AudioStopFeature,FocusDisplayFeature,SharingDeadline,HostSharingDeadline,LocalOwner,InputLeaseHost}.swift \
    Host/{FileInbox,FileOutbox,FinderSelection,SharedJob,HostFileTransfers}.swift \
    Host/{ReviewedInput,ClipboardUndo,MacClipboardBridge,HostViewOnly,EngineControl,RemoteCheckDesk}.swift \
    Shared/PowerAction.swift Host/{PowerRunner,HostPowerActions}.swift iOS/ViewerPower.swift Tests/FakePowerSystem.swift \
    Shared/KeyboardLayoutMap.swift Host/KeyboardLayoutSource.swift \
    "$session" -o "$work/check"
"$work/check" "$work/fixture.pem"
