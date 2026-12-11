#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/devradar-incident-check.XXXXXX")
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
swiftc -parse-as-library -default-isolation MainActor \
    "$root/DevRadar/NetworkTrafficModels.swift" "$root/DevRadar/TrafficAnalysis.swift" \
    "$root/DevRadar/AutomaticHTTPSEvidenceModels.swift" "$root/DevRadar/CombinedUploadEvidence.swift" \
    "$root/DevRadar/UploadEvidenceReport.swift" "$root/tests/TrafficAnalysisTests.swift" -o "$tmp/check"
"$tmp/check"
