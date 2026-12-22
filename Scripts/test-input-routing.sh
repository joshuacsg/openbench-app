#!/bin/bash
# Drive the real UIKit input views with synthetic touches, as a Mac Catalyst
# process. It opens no window and sends nothing to any Mac.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/fastport-routing.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
support="$(xcrun --sdk macosx --show-sdk-path)/System/iOSSupport"
xcrun --sdk macosx swiftc -target "$(uname -m)-apple-ios17.0-macabi" -parse-as-library -suppress-warnings \
    -module-cache-path "${CLANG_MODULE_CACHE_PATH:-$work/modules}" -swift-version 5 \
    -Fsystem "$support/System/Library/Frameworks" -I "$support/usr/lib/swift" -L "$support/usr/lib/swift" \
    Shared/{InputManager,DragCancel,ServiceBrowser,CompanionLink,HostIdentity,ScreenCoverMessage,MicrophoneSetupMessage}.swift \
    iOS/{ViewerAudio,ViewerCompanion,ViewerProfile,ToolbarLayout,ToolbarMode,ToolbarEditor,KeyClicks,TouchInputManager,PointerNudge,OneHandControls}.swift \
    iOS/{AudioDesk,ScreenCoverControl,MicrophoneSetupNote,ViewReference}.swift \
    Tests/InputRoutingTests.swift -o "$work/InputRouting"
"$work/InputRouting"
