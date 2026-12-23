#!/bin/bash
# Two viewers and one Mac on loopback TLS: moving the paired link between
# devices. Same setup as test-companion-session.sh, with that test's fakes.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/fastport-handoff.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
session="$work/Session.swift"
source Scripts/companion-fixture.sh
write_companion_fixture . "$session"
sed '/^private extension HostCompanion {$/,$d' Tests/CompanionSessionTests.swift >> "$session"
echo '#sourceLocation(file: "Tests/HandoffTests.swift", line: 1)' >> "$session"
cat Tests/HandoffTests.swift >> "$session"
swiftc -swift-version 5 -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "${FASTPORT_MODULE_CACHE:-$work/cache}" -parse-as-library -D COMPANION_SESSION_TEST \
    "${companion_sources[@]}" Shared/{InputLease,DeviceIdentity,Handoff}.swift \
    iOS/ViewerHandoff.swift Shared/Views/OverlaySpace.swift \
    Host/{HostHandoff,SessionOwner,InputLeaseHost,LocalOwner}.swift \
    "$session" -o "$work/check"
"$work/check" "$work/fixture.pem"
