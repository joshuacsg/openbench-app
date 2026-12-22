#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/openbench-recovery.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
export TMPDIR="$work"
# Same-file extension for private callback injection. Leave every connection
# unstarted so this never dials a host or needs a network entitlement.
grep -q '^        conn.start(queue: receiveQueue)$' Shared/StreamSession.swift
sed '/^        conn.start(queue: receiveQueue)$/d' Shared/StreamSession.swift > "$work/Session.swift"
cat Tests/RecoverySession.swift >> "$work/Session.swift"
swiftc -swift-version 5 -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$work/cache" -parse-as-library \
    "$work/Session.swift" Shared/{InputManager,ClipboardBlobSender,VideoDecoder,FrameReassembler,CertificateStore,Views/TrustPromptView}.swift \
    Shared/{ConnectionRoute,FailureStage,SupportReport,FailureRecorder}.swift \
    -o "$work/recovery"
"$work/recovery"
