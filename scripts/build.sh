#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "$(uname -sm)" == "Darwin arm64" ]] || { echo "Plover requires an Apple Silicon Mac."; exit 1; }
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != --versioned ) ]]; then
    echo "Usage: $0 [--versioned]" >&2
    exit 2
fi
if [[ $# == 0 ]] && ps -Ao comm | grep -F "$PWD/dist/Plover.app/Contents/" >/dev/null; then
    echo "Plover is running. Quit it or build separately with --versioned." >&2
    exit 1
fi
scripts/prepare-runtime.sh
swift build -c release --product Plover
release=$(swift build -c release --show-bin-path)
stage=$(mktemp -d "$PWD/dist/.package-XXXXXXXX")
trap 'find "$stage" -depth -delete' EXIT
app="$stage/Plover.app"
bin="$app/Contents/MacOS"
resources="$app/Contents/Resources"
mkdir -p "$bin" "$resources/runtime/bin" "$stage/Plover.iconset"
cp Resources/Info.plist "$app/Contents/"
cp "$release/Plover" "$bin/"
cp -R ThirdParty "$resources/"
cp LICENSE "$resources/"
for helper in tor guardian monero-wallet-rpc libevent-2.1.7.dylib; do
    install -m 755 ".cache/runtime/bin/$helper" "$resources/runtime/bin/$helper"
done
swiftc -parse-as-library Sources/Plover/Shore.swift scripts/Icon.swift -o "$stage/makeIcon"
"$stage/makeIcon" "$stage/Plover.iconset"
iconutil -c icns "$stage/Plover.iconset" -o "$resources/Plover.icns"
identity=${SIGN_IDENTITY:--}
timestamp=--timestamp=none
if [[ "${SIGN_TIMESTAMP:-0}" == 1 ]]; then timestamp=--timestamp; fi
for helper in libevent-2.1.7.dylib tor guardian monero-wallet-rpc; do
    # An ad hoc identity has no Team ID for matching Tor to its bundled
    # libevent. Keep the verified local Tor signature from prepare-tor.sh.
    # A Developer ID build always signs both with hardened runtime enabled.
    if [[ "$identity" == - && "$helper" == tor ]]; then
        codesign --verify --strict "$resources/runtime/bin/tor"
        continue
    fi
    codesign --force "$timestamp" --options runtime --sign "$identity" "$resources/runtime/bin/$helper"
done
codesign --force "$timestamp" --options runtime --sign "$identity" "$app"
codesign --verify --deep --strict --verbose=2 "$app"
# Leave a live wallet and its bundled helpers untouched during testing.
if [[ "${1:-}" == --versioned ]]; then
    version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
    destination="dist/Plover-$version.app"
    [[ ! -e "$destination" && ! -L "$destination" ]] || { echo "Already built $destination"; exit 1; }
    mv "$app" "$destination"
    echo "Built $PWD/$destination"
    exit 0
fi
# Preserve a previous handoff if signing or verification failed.
if [[ -e dist/Plover.app ]]; then
    [[ ! -L dist/Plover.app && "$(plutil -extract CFBundleIdentifier raw dist/Plover.app/Contents/Info.plist)" == com.moodysalem.Plover ]]
    mv dist/Plover.app "$stage/previous.app"
fi
mv "$app" dist/
echo "Built $PWD/dist/Plover.app"
