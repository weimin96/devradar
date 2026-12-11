#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
out=$(mktemp -d "${TMPDIR:-/tmp}/devradar-proxy-analytics.XXXXXX")
trap 'rm -rf "$out"' EXIT HUP INT TERM
cd "$root"
swiftc -j 1 -parse-as-library -swift-version 5 -default-isolation MainActor \
    DevRadar/TrafficAnalysis.swift DevRadar/AutomaticHTTPSEvidenceModels.swift \
    tests/ProxyAnalyticsBoundaryTests.swift -o "$out/check"
"$out/check"
