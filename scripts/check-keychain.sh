#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build --target WalletKit
obj=$(swift build --show-bin-path)
scratch=$(mktemp -d "$PWD/.build/keychain-XXXXXXXX")
trap 'find "$scratch" -depth -delete' EXIT
for module in CWalletTransport SeedBridge; do
    printf 'module %s { umbrella "%s/Sources/%s/include" export * }\n' "$module" "$PWD" "$module" >> "$scratch/module.modulemap"
done
swiftc -swift-version 5 -parse-as-library -I "$obj" -I "$obj/Modules" -I "$scratch" \
    Sources/Plover/WalletKeychain.swift Tests/KeychainChecks.swift \
    "$obj"/{SeedBridge,WalletKit,CWalletTransport}.o -lcurl -lz -o "$scratch/check"
codesign --force --timestamp=none --options runtime --identifier com.moodysalem.Plover.KeychainChecks \
    --sign "${SIGN_IDENTITY:--}" "$scratch/check"
"$scratch/check"
