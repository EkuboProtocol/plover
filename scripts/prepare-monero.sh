#!/bin/bash
# Fetch the upstream Apple Silicon CLI bundle, verify it before extraction,
# stage only the requested program, and discard the download.
set -euo pipefail
cd "$(dirname "$0")/.."

version=v0.18.5.5
archive="monero-mac-armv8-$version.tar.bz2"
bundle="monero-aarch64-apple-darwin11-$version"
archive_hash=4a485d50ffe30bcf1db92e841c554b00ef2a1eec5b134eacec5281aff00bf16c
wallet_hash=de9d80fac91f1a16f819e5fc9dcd042480b3a20a934aca498b21027f0c2d9197
daemon_hash=677be0ab6a985811fac2612d076d1fa491a418679f979e8959a8c58c0a55d39d
key_hash=7dcb19c87d41a4399b4877054111f7dbfd30531545678bc2be218bd56903904c

case "${1:-}" in
    "") program=monero-wallet-rpc; destination=.cache/runtime/bin; expected=$wallet_hash ;;
    --test-daemon) program=monerod; destination=.cache/testdaemon; expected=$daemon_hash ;;
    *) echo "Usage: $0 [--test-daemon]" >&2; exit 2 ;;
esac

check_hash() {
    printf '%s  %s\n' "$1" "$2" | /usr/bin/shasum -a 256 --check --status
}

target="$destination/$program"
if [[ -f "$target" && -x "$target" && ! -L "$target" ]] && check_hash "$expected" "$target"; then
    exit 0
fi

if ! command -v sq >/dev/null; then
    echo 'Install Sequoia to verify Monero releases (brew install sequoia-sq).' >&2
    exit 1
fi
mkdir -p "$destination"
tmp=$(mktemp -d .cache/monero-XXXXXXXX)
trap 'find "$tmp" -depth -delete' EXIT

# binaryFate 81AC591FE9C4B65C5806AFC3F0AF4D462A0BDF92
# https://docs.getmonero.org/interacting/verify-monero-binaries/
check_hash "$key_hash" scripts/monero/binaryfate.asc
sq --home none verify --signer-file scripts/monero/binaryfate.asc --cleartext \
    scripts/monero/hashes.txt > "$tmp/verified.txt"
grep -Fqx "$archive_hash  $archive" "$tmp/verified.txt"
/usr/bin/curl -q --proto '=https' --proto-redir '=https' --fail --silent --show-error \
    --location --retry 3 "https://downloads.getmonero.org/cli/$archive" -o "$tmp/$archive"
check_hash "$archive_hash" "$tmp/$archive"
/usr/bin/tar -xjf "$tmp/$archive" -C "$tmp" "$bundle/$program" "$bundle/LICENSE"
cmp "$tmp/$bundle/LICENSE" ThirdParty/monero/LICENSE
check_hash "$expected" "$tmp/$bundle/$program"
chmod 755 "$tmp/$bundle/$program"
/usr/bin/codesign --verify --strict "$tmp/$bundle/$program"
mv "$tmp/$bundle/$program" "$target"
