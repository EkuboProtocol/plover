#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
scratch=$(mktemp -d "$PWD/.build/keychain-XXXXXXXX")
trap 'find "$scratch" -depth -delete' EXIT
scripts/compile-check.sh "$scratch" Sources/Plover/WalletKeychain.swift Tests/KeychainChecks.swift
codesign --force --timestamp=none --options runtime --identifier com.moodysalem.Plover.KeychainChecks \
    --sign "${SIGN_IDENTITY:--}" "$scratch/check"
"$scratch/check"
