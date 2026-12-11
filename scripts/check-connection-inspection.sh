#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/devradar-inspection.XXXXXX")
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
swiftc -parse-as-library \
    "$root/DevRadar/NetworkTrafficModels.swift" \
    "$root/DevRadar/ConnectionInspectionOwner.swift" \
    "$root/DevRadar/ConnectionInspectionPresence.swift" \
    "$root/tests/ConnectionInspectionLeaseTests.swift" -o "$tmp/leases"
"$tmp/leases"
