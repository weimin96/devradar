#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/devradar-pid-generation.XXXXXX")
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
swiftc -O -parse-as-library -default-isolation MainActor \
    "$root/DevRadar/TrafficProcessOwnership.swift" "$root/DevRadar/NettopUploadRates.swift" \
    "$root/DevRadar/NetworkTrafficModels.swift" "$root/DevRadar/ApplicationTrafficProjection.swift" \
    "$root/DevRadar/NettopTrafficReader.swift" "$root/tests/TrafficProcessGenerationTests.swift" -o "$tmp/check"
"$tmp/check"
