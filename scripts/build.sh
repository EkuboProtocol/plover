#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "$(uname -sm)" == "Darwin arm64" ]] || { echo "Plover requires an Apple Silicon Mac."; exit 1; }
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
    cp ".cache/runtime/bin/$helper" "$resources/runtime/bin/"
done
swiftc -parse-as-library Sources/Plover/Shore.swift scripts/Icon.swift -o "$stage/makeIcon"
"$stage/makeIcon" "$stage/Plover.iconset"
iconutil -c icns "$stage/Plover.iconset" -o "$resources/Plover.icns"
identity=${SIGN_IDENTITY:--}
for helper in libevent-2.1.7.dylib tor guardian monero-wallet-rpc; do
    codesign --force --timestamp=none --options runtime --sign "$identity" "$resources/runtime/bin/$helper"
done
codesign --force --timestamp=none --options runtime --sign "$identity" "$app"
codesign --verify --deep --strict --verbose=2 "$app"
# Preserve a previous handoff if signing or verification failed.
if [[ -e dist/Plover.app ]]; then
    [[ ! -L dist/Plover.app && "$(plutil -extract CFBundleIdentifier raw dist/Plover.app/Contents/Info.plist)" == com.moodysalem.Plover ]]
    mv dist/Plover.app "$stage/previous.app"
fi
mv "$app" dist/
echo "Built $PWD/dist/Plover.app"
