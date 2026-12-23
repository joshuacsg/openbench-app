#!/bin/bash
# Drive the real UIKit input views with synthetic touches, and the real review
# sheet with late answers, as Mac Catalyst processes without an app. Nothing
# appears on screen and nothing is sent to any Mac.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/fastport-routing.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
support="$(xcrun --sdk macosx --show-sdk-path)/System/iOSSupport"
catalyst() {
    xcrun --sdk macosx swiftc -target "$(uname -m)-apple-ios17.0-macabi" -parse-as-library -suppress-warnings \
        -module-cache-path "${CLANG_MODULE_CACHE_PATH:-$work/modules}" -swift-version 5 \
        -Fsystem "$support/System/Library/Frameworks" -I "$support/usr/lib/swift" -L "$support/usr/lib/swift" "$@"
}
# StreamView's file needs the whole app. The wrapper around the input view does not.
{
    echo 'import SwiftUI'
    sed -n '/^struct InputCaptureViewRepresentable: UIViewRepresentable {$/,/^}$/p' Shared/Views/ContentView.swift
} > "$work/Representable.swift"
grep -q 'static func dismantleUIView' "$work/Representable.swift"
catalyst Shared/{InputManager,DragCancel,ServiceBrowser,CompanionLink,HostIdentity,ScreenCoverMessage,MicrophoneSetupMessage}.swift \
    Shared/KeyboardLayoutMap.swift iOS/{KeyboardLanguage,ViewerKeyboardLayout}.swift \
    iOS/{ViewerAudio,ViewerCompanion,ViewerProfile,ToolbarLayout,ToolbarMode,ToolbarEditor,KeyClicks,TouchInputManager,PointerNudge,OneHandControls}.swift \
    iOS/{AudioDesk,ScreenCoverControl,MicrophoneSetupNote,ViewReference}.swift Shared/Views/OverlaySpace.swift \
    "$work/Representable.swift" Tests/InputRoutingTests.swift -o "$work/InputRouting"
"$work/InputRouting"

# Note the live sheet when it is drawn and when it has gone. The rest is unchanged.
sed -e 's/^    var body: some View {$/&\
        let _ = { ReviewSheetTests.sheet = self }()/' \
    -e 's/^\( *\.onDisappear { .*\) }$/\1; ReviewSheetTests.gone = true }/' \
    Shared/Views/PasteModalView.swift > "$work/ReviewSheet.swift"
[[ $(grep -c 'ReviewSheetTests' "$work/ReviewSheet.swift") == 2 ]]
cat Tests/ReviewSheetTests.swift >> "$work/ReviewSheet.swift"
catalyst Shared/{InputManager,CompanionLink,HostIdentity,ReviewedInputWire,PendingSubmission,DictationHistory}.swift \
    Shared/{DictationSegments,KeyboardLayoutMap}.swift iOS/{ReviewDictation,DictationLanguages,DraftEditor,KeyboardLanguage,ViewerKeyboardLayout}.swift \
    Shared/Views/DictationHistoryView.swift iOS/{AudioDesk,ViewerReviewedInput}.swift \
    "$work/ReviewSheet.swift" -o "$work/ReviewSheet"
"$work/ReviewSheet"
