#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/openbench-recovery.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
export TMPDIR="$work"
# Same-file extension for private callback injection. Leave every connection
# unstarted so this never dials a host or needs a network entitlement.
grep -q '^        conn.start(queue: receiveQueue)$' Shared/StreamSession.swift
grep -q '^    public func sendControl(_ message: ControlMessage) {$' Shared/StreamSession.swift
grep -q '^    public func sendStylusSample(_ sample: StylusSampleData) {$' Shared/StreamSession.swift
# Also record what sendControl hands to the network, to prove what is held back.
grep -q '^        conn.send(content: packet, completion: .contentProcessed { error in$' Shared/StreamSession.swift
# Note every outgoing control message and pen sample at the top of its function.
sed -e '/^        conn.start(queue: receiveQueue)$/d' \
    -e 's/^        conn.send(content: packet, completion: .contentProcessed { error in$/        sentPackets.append(packet); &/' \
    -e '/^    public func sendControl(_ message: ControlMessage) {$/a\
        sentControls.append(message)' \
    -e '/^    public func sendStylusSample(_ sample: StylusSampleData) {$/a\
        sentPenSamples += 1' Shared/StreamSession.swift > "$work/Session.swift"
# The remote check has no way to send, post or watch input. Only its one
# read-only file may name the session.
if grep -nE 'InputManager|sendControl|sendViewerInput|Stylus|ControlMessage|CGEvent|addGlobalMonitor|addLocalMonitor|IOHID' \
        {Shared,iOS,Host}/RemoteCheck*.swift ||
   grep -nE 'StreamSession' Shared/RemoteCheck.swift iOS/RemoteCheck{Model,View}.swift Host/RemoteCheck*.swift; then
    exit 1
fi
# The card shows a failure's text as it is. A bare literal would stay in English.
if grep -nE 'fail\([^,]+, "|\.failed\("' Shared/StreamSession.swift; then exit 1; fi
cat Tests/RecoverySession.swift >> "$work/Session.swift"
swiftc -swift-version 5 -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$work/cache" -parse-as-library \
    "$work/Session.swift" iOS/{ExternalDisplayController,RoomHold,RoomHoldModel}.swift \
    Shared/{HostIdentity,ViewerAuth,PictureFreshness,MetalRenderer,InputManager,ClipboardBlobSender,VideoDecoder,FrameReassembler,CertificateStore,Views/TrustPromptView}.swift \
    Shared/{ConnectionRoute,FailureStage,SupportReport,FailureRecorder,RemoteCheck}.swift \
    iOS/RemoteCheck{Model,Video}.swift Host/RemoteCheckDesk.swift Tests/RemoteCheckFakes.swift \
    -o "$work/recovery"
"$work/recovery"
