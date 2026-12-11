#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
build=$(mktemp -d "${TMPDIR:-/tmp}/devradar-session-check.XXXXXX")
trap 'rm -rf "$build"' EXIT HUP INT TERM
cd "$root"
swiftc -parse-as-library -j 1 \
    DevRadar/ApplicationRunLoop.swift DevRadar/CaptureSessionControl.swift \
    DevRadar/DNSCaptureManager.swift DevRadar/DNSCaptureParser.swift DevRadar/DNSDiagnosticsEngine.swift \
    DevRadar/PacketCaptureManager.swift DevRadar/PacketLineAccumulator.swift \
    DevRadar/HTTPSConnectionReader.swift DevRadar/HTTPSConnectionTracker.swift \
    DevRadar/NetworkTrafficModels.swift tests/CaptureSessionControlTests.swift -o "$build/tests"
"$build/tests" "$build"
