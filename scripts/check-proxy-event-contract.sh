#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/devradar-proxy-event.XXXXXX")
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
(cd "$root/capture-proxy" && GOTOOLCHAIN=local GOPROXY=off DEVRADAR_TEST_TRANSCRIPT="$tmp/events.ndjson" go test -p 1 -count=1 -run '^TestReporter(WireContract|BrokenAndConcurrentOutput|CounterLimits)$' .)
swiftc -parse-as-library -j 1 "$root/DevRadar/ProxySessionLedger.swift" "$root/tests/ProxySessionLedgerTests.swift" -o "$tmp/check"
"$tmp/check" "$tmp/events.ndjson"
