#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test -x "${PLOVER_TEST_BUNDLE:-dist/Plover.app}/Contents/MacOS/Plover" || { echo "Run scripts/build.sh first"; exit 1; }
# Exercise library loading after signing without joining the Tor network.
"${PLOVER_TEST_BUNDLE:-dist/Plover.app}/Contents/Resources/runtime/bin/tor" --version >/dev/null
mkdir -p .build
scratch=$(mktemp -d "$PWD/.build/interface-XXXXXXXX")
trap 'find "$scratch" -depth -delete' EXIT
scripts/compile-check.sh "$scratch" -D INTERFACE_CHECK \
    Sources/Plover/*.swift Tests/InterfaceChecks.swift Tests/SlowNode.swift Tests/LockedCatchUp.swift \
    Tests/WalletKitTests/PolyseedTests.swift Tests/WalletKitTests/CheckSupport.swift Tests/WalletKitTests/FakeChain.swift
"$scratch/check" "$@"
