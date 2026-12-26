#!/bin/bash
# SIGN_IDENTITY=<identity> scripts/dmg.sh dist/Plover-0.1.1.app [--timestamp]
# Pass --timestamp for Developer ID releases. Signing alone does not notarize.
set -euo pipefail
cd "$(dirname "$0")/.."

fail() { echo "$*" >&2; exit 1; }
[[ $# == 1 || ( $# == 2 && "${2:-}" == --timestamp ) ]] ||
    fail "Usage: $0 dist/Plover-VERSION.app [--timestamp]"
[[ -n "${SIGN_IDENTITY:-}" && "$SIGN_IDENTITY" != "-" ]] ||
    fail "Set SIGN_IDENTITY to the certificate used to sign the app."
app=$1
[[ -d "$app" && ! -L "$app" && -d dist && ! -L dist ]] || fail "Missing app or unsafe path."
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "Invalid version."
filename="Plover-$version-arm64.dmg"
for output in "dist/$filename" dist/SHA256SUMS; do
    [[ ! -e "$output" && ! -L "$output" ]] || fail "Refusing to overwrite $output."
done

stage=$(mktemp -d "$PWD/dist/.dmg-XXXXXXXX")
mountpoint="$stage/volume"
cleanup() {
    # A failed verification must not leave the image mounted or walk its tree.
    if [[ -d "$mountpoint" && "$(stat -f %d "$mountpoint")" != "$(stat -f %d "$stage")" ]]; then
        hdiutil detach "$mountpoint" -quiet || hdiutil detach "$mountpoint" -force -quiet
    fi
    find -x "$stage" -depth -delete
}
trap cleanup EXIT
trap 'exit 1' INT HUP TERM

# Compare the leaf certificates directly. The helpers live under Resources
# where --deep alone need not treat them as separately signed executables.
codesign -d --extract-certificates="$stage/source-" "$app"
[[ -s "$stage/source-0" ]] || fail "The app needs a certificate signature."
checked=0
verify_signature() {
    checked=$((checked + 1))
    codesign --verify --strict "$1"
    codesign -d --extract-certificates="$stage/check-$checked-" "$1"
    cmp -s "$stage/source-0" "$stage/check-$checked-0" || fail "Unexpected signer for $1."
}
verify_app() {
    local bundle="$1" plist="$1/Contents/Info.plist" helper
    [[ "$(plutil -extract CFBundleIdentifier raw "$plist")" == com.moodysalem.Plover &&
       "$(plutil -extract CFBundleShortVersionString raw "$plist")" == "$version" ]] ||
        fail "Wrong bundle identifier or version."
    codesign --verify --deep --strict --verbose=2 "$bundle"
    verify_signature "$bundle"
    lipo "$bundle/Contents/MacOS/Plover" -verify_arch arm64
    for helper in libevent-2.1.7.dylib tor guardian monero-wallet-rpc; do
        verify_signature "$bundle/Contents/Resources/runtime/bin/$helper"
        lipo "$bundle/Contents/Resources/runtime/bin/$helper" -verify_arch arm64
    done
}
verify_app "$app"
timestamp=--timestamp=none
if [[ "${2:-}" == --timestamp ]]; then
    # Developer ID issuer and application leaf OIDs from Apple TN3127.
    developer_id='anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists
                  and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
    codesign --verify -R="$developer_id" "$app" ||
        fail "Timestamped distribution requires a Developer ID Application signature."
    timestamp=--timestamp
fi

mkdir "$stage/root" "$mountpoint"
ditto --norsrc "$app" "$stage/root/Plover.app"
ln -s /Applications "$stage/root/Applications"
cat > "$stage/root/Read Me.txt" <<EOF
Plover $version for Apple silicon

This alpha is for testing. Use a new, disposable stagenet wallet.
Never enter an existing seed or send real funds. No independent security
audit has been completed.

Verify the download and signatures before dragging Plover to Applications.
https://github.com/moodysalem/plover/blob/main/docs/VERIFY.md
EOF

image="$stage/$filename"
hdiutil create -quiet -srcfolder "$stage/root" -volname "Plover $version" \
    -fs HFS+ -format UDZO -nospotlight "$image"
codesign --sign "$SIGN_IDENTITY" "$timestamp" --identifier com.moodysalem.Plover.dmg "$image"
verify_signature "$image"
hdiutil verify "$image"
hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$mountpoint" "$image"
verify_app "$mountpoint/Plover.app"
[[ "$(readlink "$mountpoint/Applications")" == /Applications ]] || fail "Missing Applications link."
cmp "$stage/root/Read Me.txt" "$mountpoint/Read Me.txt"
hdiutil detach "$mountpoint" -quiet

# link(1) cannot replace an existing file, even if another build raced us.
(cd "$stage" && shasum -a 256 "$filename" > SHA256SUMS)
link "$image" "dist/$filename"
if ! link "$stage/SHA256SUMS" dist/SHA256SUMS; then
    if [[ "$image" -ef "dist/$filename" ]]; then unlink "dist/$filename"; fi
    fail "Could not publish SHA256SUMS."
fi
cat dist/SHA256SUMS
