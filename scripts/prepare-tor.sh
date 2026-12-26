#!/bin/bash
# Stage Tor's authenticated Apple Silicon client, without Tor Browser or transports.
set -euo pipefail
cd "$(dirname "$0")/.."
version=16.0.4
bundle="tor-expert-bundle-macos-aarch64-$version.tar.gz"
sha=cad68d130daeaa24a10a6dd3c42174f5c20cbc0a91e84a9e0a88422fafebf0c8
cert=scripts/tor/torbrowser.asc
fingerprint=EF6E286DDA85EA2A4BA7DE684E2C6E8793298290
lib=libevent-2.1.7.dylib
bin=.cache/runtime/bin
mkdir -p "$bin"

# Verify both files even on offline rebuilds. A different codesign version
# can yield a different signature, in which case fetch and verify upstream.
digest() { shasum -a 256 "$1" | awk '{print $1}'; }
if [[ -x "$bin/tor" && ! -L "$bin/tor" && -f "$bin/$lib" && ! -L "$bin/$lib" ]] &&
   [[ "$(digest "$bin/tor")" == cb9e2d13313b24250726e80dcc2d9bc08b75337ce8b5559a972329810fc55395 ]] &&
   [[ "$(digest "$bin/$lib")" == d51339ae695865b911c56c6d4da9a4084a74c9484c856c4fa5c22440ba82e0b9 ]]; then
    exit 0
fi

command -v sq >/dev/null || { echo "Install Sequoia with brew install sequoia-sq" >&2; exit 1; }
[[ "$(sq --home none keyring list "$cert" | awk '{print $2}')" == "$fingerprint" ]] ||
    { echo "Unexpected Tor signing certificate" >&2; exit 1; }

work=$(mktemp -d .cache/tor.XXXXXXXX)
trap 'find "$work" -depth -delete' EXIT
for base in https://dist.torproject.org/torbrowser https://archive.torproject.org/tor-package-archive/torbrowser; do
    if curl -q --proto '=https' --location --fail --show-error --silent --retry 2 \
        --output "$work/$bundle" "$base/$version/$bundle"; then
        break
    fi
done

printf '%s  %s\n' "$sha" "$work/$bundle" | shasum -a 256 -c -
sq --home none verify --signer-file "$cert" \
    --signature-file "scripts/tor/$bundle.asc" "$work/$bundle"
tar -xzf "$work/$bundle" -C "$work" tor/tor "tor/$lib" docs/{tor,libevent,openssl}.txt
for notice in tor libevent openssl; do
    cmp "$work/docs/$notice.txt" "ThirdParty/tor/$notice.txt"
done
# The expert bundle's @executable_path adjustment leaves a stale linker
# signature. Replace it only after both independent integrity checks pass.
codesign --force --sign - --timestamp=none "$work/tor/tor"
codesign --verify "$work/tor/tor"
codesign --verify "$work/tor/$lib"
mv "$work/tor/$lib" "$bin/$lib"
mv "$work/tor/tor" "$bin/tor"
"$bin/tor" --version
