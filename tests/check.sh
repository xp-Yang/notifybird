#!/bin/bash
# No package manager, provider account, Apple team, live inbox or network required.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
if [[ $(uname -s) != Darwin ]]; then echo 'Needs macOS and the Xcode command-line tools.' >&2; exit 2; fi
temp=$(mktemp -d)
trap 'rm -f "$temp/check"; rmdir "$temp"' EXIT
plutil -lint ios/Local/Info.plist ios/notifybird.xcodeproj/project.pbxproj
sources=(ios/Local/Local{Core,Event,Intake,Transfer,Vault,Index,Pages,Cache,Batch,Model,Library,Action}.swift)
if [[ "${1:-}" == --bench ]]; then
    xcrun swiftc -swift-version 6 -O "${sources[@]}" tests/StorageBench.swift -o "$temp/check"
    "$temp/check" "${2:-100000}"
    exit
fi
xcrun swiftc -swift-version 6 "${sources[@]}" tests/LocalTests.swift -o "$temp/check"
"$temp/check"
if [[ "${1:-}" == --simulator ]]; then python3 tests/simulator.py; fi
