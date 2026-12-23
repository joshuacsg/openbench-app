#!/bin/bash
# Sourced by the session, compatibility, identity and handoff checks.
# Keep the production protocol and state machines. Only replace the platform,
# persisted settings, Keychain and endpoints. Never use a real pairing.
# Sources the session needs that are newer than build 29.
companion_newer=(Shared/HostIdentity.swift Shared/ScreenCoverMessage.swift Shared/MicrophoneSetupMessage.swift
       iOS/AudioDesk.swift iOS/ScreenCoverControl.swift iOS/MicrophoneSetupNote.swift
       Host/ScreenCover.swift Host/ScreenCoverFeature.swift Host/MicrophoneSetup.swift)
companion_sources=(Shared/CompanionLink.swift iOS/{CommandPalette,ViewerAudio}.swift "${companion_newer[@]}")

write_companion_fixture() {
    local root=$1 source=$2
    {
        echo 'import Combine'
        sed -e '/^import AppKit$/d' -e '/^import ApplicationServices$/d' \
            -e 's/on: CompanionLink.port/on: .any/' "$root/Host/HostCompanion.swift"
        echo
        sed -e 's/^#if os(iOS)$/#if COMPANION_SESSION_TEST/' -e '/^import SwiftUI$/d' \
            -e 's/port: CompanionLink.port/port: Loopback.port/' "$root/iOS/ViewerCompanion.swift"
        echo
    } | sed -e 's/CompanionKey/MemoryKey/g' -e 's/UserDefaults/MemoryDefaults/g' \
            -e 's/CompanionLink.parameters/Loopback.parameters/g' > "$source"

    # Fail closed if the production endpoint construction changes.
    grep -Fq 'NWListener(using: parameters, on: .any)' "$source"
    grep -Fq 'NWConnection(host: .init(address), port: Loopback.port,' "$source"
    [[ $(grep -c 'Loopback.parameters(key: key)' "$source") == 2 ]]
    if grep -En 'Companion(Link\.(port|parameters)|Key)|UserDefaults|^import (AppKit|ApplicationServices|SwiftUI)' "$source"; then
        exit 1
    fi
}
