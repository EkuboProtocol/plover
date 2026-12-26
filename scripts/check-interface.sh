#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test -x "${PLOVER_TEST_BUNDLE:-dist/Plover.app}/Contents/MacOS/Plover" || { echo "Run scripts/build.sh first"; exit 1; }
swift build --target WalletKit
obj=$(swift build --show-bin-path)
scratch=$(mktemp -d "$PWD/.build/interface-XXXXXXXX")
trap 'find "$scratch" -depth -delete' EXIT
for module in CWalletTransport SeedBridge; do
    printf 'module %s { umbrella "%s/Sources/%s/include" export * }\n' "$module" "$PWD" "$module" >> "$scratch/module.modulemap"
done
swiftc -swift-version 5 -parse-as-library -D INTERFACE_CHECK -I "$obj" -I "$obj/Modules" -I "$scratch" \
    Sources/Plover/*.swift Tests/InterfaceChecks.swift Tests/WalletKitTests/PolyseedTests.swift \
    "$obj"/{SeedBridge,WalletKit,CWalletTransport}.o \
    -lcurl -lz -o "$scratch/check"
"$scratch/check" "$@"
