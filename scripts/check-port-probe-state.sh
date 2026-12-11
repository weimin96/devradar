#!/bin/sh
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
out=$(mktemp -d -t devradar-port-probe)
trap 'rm -rf "$out"' EXIT HUP INT TERM
swiftc -parse-as-library \
    "$root/DevRadar/PortScanner.swift" "$root/DevRadar/ProjectModels.swift" "$root/DevRadar/ProjectCommand.swift" \
    "$root/DevRadar/PortWebProbeState.swift" "$root/DevRadar/AppPortScanner.swift" \
    "$root/tests/LoopbackWebProbeCheck.swift" "$root/tests/PortWebProbeStateTests.swift" -o "$out/port-probe-checks"
"$out/port-probe-checks" "$@"
