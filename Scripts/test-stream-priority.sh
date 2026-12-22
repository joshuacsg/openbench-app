#!/bin/bash
# The trial's wiring in the real StreamSession: what reaches the network, and
# that stored settings survive a preset. Nothing is dialed. A private home
# folder keeps this Mac's own settings out of it.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/fastport-priority.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/home/Library/Preferences"
grep -q '^        conn.start(queue: receiveQueue)$' Shared/StreamSession.swift
grep -q '^        conn.send(content: packet, completion: .contentProcessed { error in$' Shared/StreamSession.swift
sed -e '/^        conn.start(queue: receiveQueue)$/d' \
    -e 's/^        conn.send(content: packet, completion: .contentProcessed { error in$/        sentPackets.append(packet); &/' \
    Shared/StreamSession.swift > "$work/Session.swift"
cat Tests/StreamPrioritySession.swift >> "$work/Session.swift"
swiftc -swift-version 5 -target "$(uname -m)-apple-macosx14.0" -module-cache-path "$work/cache" -parse-as-library \
    "$work/Session.swift" iOS/{ExternalDisplayController,RoomHold,RoomHoldModel,StreamPriorityControl,StreamPriorityTrial}.swift \
    Shared/{StreamPriority,HostIdentity,ViewerAuth,ConnectionRoute,FailureStage,PictureFreshness,MetalRenderer,InputManager,ClipboardBlobSender,VideoDecoder,FrameReassembler,CertificateStore,Views/TrustPromptView}.swift \
    -o "$work/priority"
CFFIXED_USER_HOME="$work/home" "$work/priority"
