#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/devradar-primary-check.XXXXXX")
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
swiftc -parse-as-library -j 1 -default-isolation MainActor \
    "$root/DevRadar/NettopUploadRates.swift" "$root/DevRadar/NettopTrafficReader.swift" \
    "$root/tests/NettopPrimaryFrameTests.swift" -o "$tmp/check"
"$tmp/check"
