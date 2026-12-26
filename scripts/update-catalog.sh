#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
pin=91e7a9a1aa85ff82a9ac1ac7b12501c3e116779d
source=${1:-.cache/feather}
if [ ! -d "$source" ]; then
  git clone --no-checkout --filter=blob:none https://github.com/feather-wallet/feather.git "$source"
  git -C "$source" checkout --detach "$pin"
fi
test "$(git -C "$source" rev-parse HEAD)" = "$pin"
git -C "$source" diff --quiet HEAD -- src/assets
mkdir -p .build
tmp=$(mktemp -d "$PWD/.build/catalog-XXXXXX")
trap 'find "$tmp" -delete' EXIT
(cd tools/catalog; blood test && blood check && blood lint && blood build -o "$tmp/catalog")
"$tmp/catalog" "$source/src/assets" > "$tmp/Snapshot.swift"
mv "$tmp/Snapshot.swift" Sources/WalletKit/
