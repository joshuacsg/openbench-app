#!/bin/bash
# The real HostManager with a stand-in engine. A private home folder keeps it
# away from this Mac's settings and logs. No capture, input, Keychain or ports.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/openbench-host.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/home/Library/Logs" "$work/home/Library/Preferences"
# Whatever the app target compiles, except its entry point.
sources=()
while read -r path; do sources+=("$path"); done < <(python3 - <<'PY'
import importlib.util
spec = importlib.util.spec_from_file_location("files", "Scripts/project-files.py")
files = importlib.util.module_from_spec(spec)
spec.loader.exec_module(files)
members = files.membership(files.pbx("FastPort").read_text(encoding="utf-8"), "FastPort")
print("\n".join(sorted(p for p, t in members.items() if "host" in t and p != "Host/HostApp.swift")))
PY
)
xcrun --sdk macosx swiftc -swift-version 5 -target "$(uname -m)-apple-macosx14.0" -parse-as-library \
    -module-cache-path "$work/modules" -import-objc-header Host/CGVirtualDisplayPrivate.h \
    "${sources[@]}" Tests/HostLifecycle.swift -o "$work/host-lifecycle-test"
CFFIXED_USER_HOME="$work/home" "$work/host-lifecycle-test" "$work" 2>&1 | grep '^Host lifecycle\|[Ff]atal'
