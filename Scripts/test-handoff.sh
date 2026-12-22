#!/bin/bash
# Two viewers and one Mac on loopback TLS: moving the paired link between
# devices. Same setup as test-companion-session.sh, with that test's fakes.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/fastport-handoff.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
session="$work/Session.swift"
{
    echo 'import Combine'
    sed -e '/^import AppKit$/d' -e '/^import ApplicationServices$/d' \
        -e 's/on: CompanionLink.port/on: .any/' Host/HostCompanion.swift
    sed -e 's/^#if os(iOS)$/#if COMPANION_SESSION_TEST/' -e '/^import SwiftUI$/d' \
        -e 's/port: CompanionLink.port/port: Loopback.port/' iOS/ViewerCompanion.swift
} | sed -e 's/CompanionKey/MemoryKey/g' -e 's/UserDefaults/MemoryDefaults/g' \
        -e 's/CompanionLink.parameters/Loopback.parameters/g' > "$session"
if grep -En 'Companion(Link\.(port|parameters)|Key)|UserDefaults' "$session"; then exit 1; fi
sed '/^private extension HostCompanion {$/,$d' Tests/CompanionSessionTests.swift >> "$session"
echo '#sourceLocation(file: "Tests/HandoffTests.swift", line: 1)' >> "$session"
cat Tests/HandoffTests.swift >> "$session"
swiftc -swift-version 5 -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "${FASTPORT_MODULE_CACHE:-$work/cache}" -parse-as-library -D COMPANION_SESSION_TEST \
    Shared/{CompanionLink,HostIdentity,InputLease,DeviceIdentity,Handoff}.swift \
    iOS/{CommandPalette,ViewerAudio,ViewerHandoff}.swift \
    Host/{HostHandoff,SessionOwner,InputLeaseHost,LocalOwner}.swift \
    "$session" -o "$work/check"
"$work/check" "$work/fixture.pem"
