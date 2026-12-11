#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/devradar-storage-invariants.XXXXXX")
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
set --
for source in NetworkTrafficMonitor NetworkTrafficHistoryStore NetworkTrafficModels ApplicationTrafficProjection \
    NettopUploadRates NettopTrafficReader ConnectionInspectionOwner TrafficProcessOwnership ApplicationRunLoop IgnoreRules \
    AutomaticHTTPSRecordArchive AutomaticHTTPSEvidenceModels AutomaticHTTPSEvidence HTTPSConnectionReader \
    HTTPSConnectionTracker TrafficAnalysis PortScanner ProjectModels ProjectCommand; do
    set -- "$@" "$root/DevRadar/$source.swift"
done
swiftc -j 1 -parse-as-library -swift-version 5 -default-isolation MainActor "$@" \
    "$root/tests/NetworkStorageInvariantsTests.swift" -o "$tmp/check"
"$tmp/check"
