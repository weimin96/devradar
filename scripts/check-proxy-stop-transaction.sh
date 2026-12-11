#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
build=$(mktemp -d "${TMPDIR:-/tmp}/devradar-proxy-stop-check.XXXXXX")
trap 'rm -rf "$build"' EXIT HUP INT TERM
cd "$root"
swiftc -swift-version 5 -default-isolation MainActor -parse-as-library -j 1 \
    DevRadar/ApplicationRunLoop.swift DevRadar/ProxySessionLedger.swift DevRadar/LocalProxyManager.swift \
    DevRadar/SystemProxyController.swift DevRadar/ProxySessionExport.swift \
    DevRadar/ProjectModels.swift DevRadar/ProjectCommand.swift DevRadar/NetworkTrafficModels.swift \
    tests/ProxyStopTransactionTests.swift -o "$build/tests"
"$build/tests"
