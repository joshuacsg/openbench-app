#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/openbench-frame-delivery.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
export TMPDIR="$work"

# Enable only the thumbnail/snapshot blocks. Keep the macOS imports and
# lifecycle. Match the first declaration or statement, ignoring comments.
awk '
    /^#if canImport\(UIKit\)$/ {
        guardLine = $0
        comments = ""
        while (getline > 0 && /^[[:space:]]*(\/\/.*)?$/) comments = comments $0 ORS
        if (/var thumbnail: UIImage|func nextFrameJPEG\(|if (frame\.)?thumbnail|let thumbnailCIContext/) {
            print "#if os(macOS)"
            enabled++
        } else {
            print guardLine
        }
        printf "%s", comments
    }
    { print }
    END { if (enabled != 6) exit 1 }
' Shared/StreamSession.swift > "$work/Session.swift" || {
    echo "Check UIKit guards in Shared/StreamSession.swift" >&2
    exit 1
}
# Same-file access to the real receive callback and pending request.
cat Tests/FrameDelivery.swift >> "$work/Session.swift"
swiftc -swift-version 5 -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$work/cache" -parse-as-library \
    "$work/Session.swift" Watch/RemoteProtocol.swift \
    Shared/{HostIdentity,ConnectionRoute,ViewerAuth,PictureFreshness,InputManager,ClipboardBlobSender,VideoDecoder,FrameReassembler,CertificateStore,Views/TrustPromptView}.swift \
    -o "$work/frame-delivery"
"$work/frame-delivery"
