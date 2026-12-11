#!/bin/sh
set -eu
project_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
checks_directory=$(mktemp -d "${TMPDIR:-/tmp}/devradar-archive-checks.XXXXXX")
trap 'rm -rf "$checks_directory"' EXIT HUP INT TERM
swiftc -parse-as-library \
    "$project_root/DevRadar/AutomaticHTTPSEvidenceModels.swift" \
    "$project_root/DevRadar/AutomaticHTTPSRecordArchive.swift" \
    "$project_root/tests/ArchiveClearingTests.swift" \
    -o "$checks_directory/archive-checks"
"$checks_directory/archive-checks"
