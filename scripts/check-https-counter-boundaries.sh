#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/devradar-https-counter.XXXXXX")
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
cd "$root"
swiftc -swift-version 5 -j 1 -parse-as-library -default-isolation MainActor DevRadar/HTTPSConnectionTracker.swift \
    DevRadar/HTTPSConnectionReader.swift tests/HTTPSCounterBoundaryTests.swift -o "$tmp/bounds"
"$tmp/bounds"
swiftc -swift-version 5 -j 1 -parse-as-library -default-isolation MainActor DevRadar/HTTPSConnectionTracker.swift \
    DevRadar/HTTPSConnectionReport.swift tests/HTTPSConnectionTrackerTests.swift -o "$tmp/tracker"
"$tmp/tracker"
