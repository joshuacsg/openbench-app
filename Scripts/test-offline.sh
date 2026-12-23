#!/bin/bash
# Run the macOS offline checks. FLUX_HOST optionally selects a local echo binary.
set -euo pipefail

flux="${FLUX_HOST:-$HOME/Documents/GitHub/flux/target/release/flux-host}"
[[ "$flux" = /* ]] || flux="$PWD/$flux"
cd "$(dirname "$0")/.."
python3 Scripts/spec-matrix.py --check
work=$(mktemp -d "${TMPDIR:-/tmp}/openbench-offline.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
export TMPDIR="$work"
export CLANG_MODULE_CACHE_PATH="$work/modules"

target="$(uname -m)-apple-macosx14.0"
swift_test() {
    local name=$1
    shift
    echo "==> $name"
    xcrun --sdk macosx swiftc -target "$target" -parse-as-library \
        -module-cache-path "$work/modules" -swift-version 6 -warnings-as-errors \
        "$@" -o "$work/$name"
    "$work/$name"
}

swift_test SavedHosts Shared/SavedHosts.swift Tests/SavedHostsTests.swift
swift_test ManualHost iOS/HostPickerTools.swift Tests/ManualHostTests.swift
swift_test ViewerProfile Shared/ServiceBrowser.swift iOS/{ViewerProfile,ToolbarLayout,ViewerCompanion}.swift Tests/ViewerProfileTests.swift
swift_test TrackpadGestures -D TRACKPAD_GESTURE_TESTS Shared/InputManager.swift
swift_test Shortcuts Shared/InputManager.swift iOS/{CommandPalette,ShortcutRecorder}.swift Tests/ShortcutTests.swift
swift_test TouchInput Shared/InputManager.swift iOS/TouchInputManager.swift Tests/TouchInputTests.swift
swift_test FrameReassembler -D FRAME_REASSEMBLER_TESTS Shared/FrameReassembler.swift
swift_test InputDeck iOS/ViewerInputDeck.swift Tests/InputDeckTests.swift
swift_test Minimap Shared/Views/MinimapView.swift Tests/MinimapTests.swift
swift_test KeyClicks iOS/KeyClicks.swift Tests/KeyClickTests.swift
swift_test WatchControls Watch/RemoteProtocol.swift Tests/WatchControls.swift
swift_test CompanionLink Shared/CompanionLink.swift Tests/CompanionLinkTests.swift
swift_test PairingForm -D PAIRING_FORM_TESTS Shared/CompanionLink.swift \
    iOS/MacPairingView.swift Tests/PairingFormTests.swift
swift_test AdaptiveRequest iOS/ViewerCompanion.swift Tests/AdaptiveRequestTests.swift
swift_test MacCommands Host/MacCommands.swift Tests/MacCommandTests.swift

display=(-import-objc-header Host/CGVirtualDisplayPrivate.h Host/{VirtualDisplay,VirtualDisplayManager}.swift)
host=("${display[@]}" Shared/CompanionLink.swift Shared/HostIdentity.swift Host/{HostCompanion,MacAudioSource,MicrophoneOutput,MacCommands}.swift)
swift_test AdaptiveDisplay "${display[@]}" Tests/AdaptiveDisplayTests.swift
swift_test StreamAttachment "${host[@]}" Tests/StreamAttachmentTests.swift
swift_test Clipboard "${host[@]}" Shared/ClipboardUndoWire.swift Host/{ClipboardUndo,MacClipboardBridge}.swift Tests/ClipboardTests.swift

# One file per test: swiftc arguments, paths from the repository root. Add
# Tests/offline/<Name>.args instead of editing this list.
for manifest in Tests/offline/*.args; do
    [[ -e "$manifest" ]] || continue
    arguments=()
    while read -r line; do
        [[ -z "$line" || "$line" == \#* ]] || arguments+=("$line")
    done < "$manifest"
    swift_test "$(basename "$manifest" .args)" "${arguments[@]}"
done

echo "==> project membership"
Scripts/project-files.py check

# These scripts manage their own specialized fixtures and compiler flags.
for script in Scripts/test-exclusions.sh Scripts/test-localizations.py Scripts/test-audio.sh Microphone/test.sh Microphone/test-package.sh \
              Scripts/test-recovery.sh Scripts/test-frame-delivery.sh Scripts/test-companion-session.sh \
              Scripts/test-companion-compat.sh Scripts/test-handoff.sh Scripts/test-host-lifecycle.sh Scripts/test-input-routing.sh Scripts/test-stream-priority.sh; do
    echo "==> $script"
    "$script"
done

if [[ -f "$flux" && -x "$flux" ]]; then
    echo "==> Scripts/test-stream-identity.sh"
    FLUX_HOST="$flux" Scripts/test-stream-identity.sh
    echo "==> Scripts/test-identity-link.sh"
    FLUX_HOST="$flux" Scripts/test-identity-link.sh
else
    echo "SKIP StreamIdentity and IdentityLink: no executable at $flux. Set FLUX_HOST to a local flux-host binary."
fi
echo "All enabled offline checks passed."
