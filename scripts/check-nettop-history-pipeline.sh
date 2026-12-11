#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/devradar-nettop-history.XXXXXX")
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
swiftc -parse-as-library \
    "$root/DevRadar/NettopUploadRates.swift" "$root/DevRadar/NettopTrafficReader.swift" \
    "$root/DevRadar/NetworkTrafficModels.swift" "$root/DevRadar/NetworkTrafficHistoryStore.swift" \
    "$root/DevRadar/ApplicationTrafficProjection.swift" "$root/tests/NettopHistoryPipelineTests.swift" \
    -o "$tmp/check"
"$tmp/check"
