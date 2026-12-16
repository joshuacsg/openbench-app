#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out=${1:-"$PWD/build"}
bundle="$out/FastPortMicrophone.driver"
if [[ -e "$bundle" ]]; then
    echo "Choose a fresh output directory. $bundle already exists." >&2
    exit 1
fi
mkdir -p "$bundle/Contents/MacOS"
plutil -lint Info.plist
cp Info.plist "$bundle/Contents/"
xcrun --sdk macosx clang -arch arm64 -arch x86_64 -mmacosx-version-min=14.0 \
    -std=c11 -O2 -Wall -Wextra -Werror -Wno-unused-parameter -fvisibility=hidden \
    -bundle Driver.c -framework CoreFoundation -framework Security \
    -o "$bundle/Contents/MacOS/FastPortMicrophone"
echo "$bundle"
