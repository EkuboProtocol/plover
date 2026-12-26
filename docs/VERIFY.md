# Verify Plover 0.1.5 alpha

**Use a new, disposable Stagenet wallet.** Mainnet is enabled. Never enter a real seed, import a funded wallet or send real money. Plover has had no independent security audit. Signing and notarization do not establish that the wallet is safe for funds or that the binary matches the source.

This guide covers the Developer ID release for Apple silicon Macs running macOS 14 or later. See [system requirements and tested versions](../README.md#system-requirements). For older downloads, follow the guide for [0.1.4](https://github.com/moodysalem/plover/blob/v0.1.4/docs/VERIFY.md), [0.1.3](https://github.com/moodysalem/plover/blob/v0.1.3/docs/VERIFY.md), [0.1.2](https://github.com/moodysalem/plover/blob/v0.1.2/docs/VERIFY.md) or the [0.1.1 development build](VERIFY-0.1.1.md).

## Expected release

| Item | Expected value |
| --- | --- |
| Disk image | `Plover-0.1.5-arm64.dmg` |
| Image digest | SHA-256 in the [release notes](https://github.com/moodysalem/plover/releases/tag/v0.1.5) and the attached `SHA256SUMS` file |
| App identifier | `com.moodysalem.Plover` |
| Signing identity | `Developer ID Application: Ekubo, Inc. (25NDUU3KKC)` |
| Apple Team ID | `25NDUU3KKC` |
| Notarization | Apple ticket stapled to the final DMG |

The SHA-256 fingerprint of the leaf signing certificate for the DMG, app and four helpers is

```text
7A:C1:CF:B2:2F:73:9A:D1:BA:B5:B9:5E:3A:D1:03:1F:30:0D:4E:A1:3D:E2:5D:6E:96:BC:08:5E:11:3C:51:E3
```

Confirm the fingerprint and release digest with the maintainer through an independent channel. An attacker who controls the repository could replace both the download and its checksum. The certificate fingerprint and disk image digest identify different things.

## Check the download before opening it

Download the DMG and `SHA256SUMS` from the same release into an empty folder. In Terminal, change to that folder and run the following commands. They do not launch Plover. macOS may contact Apple during verification. **Stop on any error, unexpected signer or mismatch.** Keep Gatekeeper and quarantine protections enabled.

```sh
image=Plover-0.1.5-arm64.dmg
shasum -a 256 "$image"
cat SHA256SUMS
hdiutil verify "$image"
codesign --verify --strict --verbose=2 "$image"
codesign -dv --verbose=4 "$image"
spctl --assess --type open --context context:primary-signature --verbose=4 "$image"
```

Compare both checksum lines with the release notes. The signatures should show the expected authority, team and a secure timestamp. Gatekeeper should accept the image as notarized Developer ID software. With Apple's `stapler` tool installed, also run `xcrun stapler validate "$image"` to check the attached ticket. Only the DMG needs this step.

## Inspect the app and helpers

The commands below mount the verified DMG read-only at a fresh path, check the app and its four bundled helpers, and unmount the image. They require a matching checksum, app identifier, version and signing certificate. Review the commands before running them.

```sh
/bin/bash <<'VERIFY'
set -euo pipefail
image=Plover-0.1.5-arm64.dmg
expected=7A:C1:CF:B2:2F:73:9A:D1:BA:B5:B9:5E:3A:D1:03:1F:30:0D:4E:A1:3D:E2:5D:6E:96:BC:08:5E:11:3C:51:E3
digest=$(shasum -a 256 "$image")
[[ "$digest" == "$(cat SHA256SUMS)" ]] || { echo 'Unexpected checksum'; exit 1; }
work=$(mktemp -d)
volume="$work/volume"
mounted=0
cleanup() {
    if [[ "$mounted" == 1 ]]; then hdiutil detach "$volume" || return 1; fi
    find "$work" -maxdepth 1 -type f -name 'leaf-*' -delete
    if [[ -d "$volume" ]]; then rmdir "$volume"; fi
    rmdir "$work"
}
trap cleanup EXIT
mkdir "$volume"

verify_signer() {
    local file="$1" actual
    echo "Verifying $file"
    codesign --verify --strict -R='anchor apple generic and certificate leaf[subject.OU] = "25NDUU3KKC"' "$file"
    codesign -dv --verbose=4 "$file" 2>&1 | grep '^Timestamp='
    codesign -d --extract-certificates="$work/leaf-" "$file"
    actual=$(openssl x509 -inform der -in "$work/leaf-0" -noout -fingerprint -sha256)
    [[ "${actual#*=}" == "$expected" ]] || { echo 'Unexpected signer'; exit 1; }
    find "$work" -maxdepth 1 -type f -name 'leaf-*' -delete
}

verify_signer "$image"
hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$volume" "$image"
mounted=1
app="$volume/Plover.app"
plist="$app/Contents/Info.plist"
[[ "$(plutil -extract CFBundleIdentifier raw "$plist")" == com.moodysalem.Plover ]]
[[ "$(plutil -extract CFBundleShortVersionString raw "$plist")" == 0.1.5 ]]
codesign --verify --deep --strict --verbose=2 "$app"
verify_signer "$app"
bin="$app/Contents/Resources/runtime/bin"
[[ "$(find "$bin" -mindepth 1 -maxdepth 1 | wc -l)" -eq 4 ]]
for helper in guardian monero-wallet-rpc tor libevent-2.1.7.dylib; do
    verify_signer "$bin/$helper"
done
spctl --assess --type execute --verbose=4 "$app"
echo 'App and helper checks passed.'
VERIFY
```

If all checks pass, reopen the verified DMG and drag Plover to Applications. If macOS rejects the download, stop and report the failure without sharing wallet data.

## Check Tor node selection

Create a disposable Stagenet wallet offline. When opening it with automatic Tor selection, Plover asks up to three bundled onion nodes for their public status, one at a time, through Tor. It stops at the first responsive node that reports it is synced. These checks happen before the wallet opens. Each contacted node can observe the timing of its status request, and a node can misreport its status.

Only the selected node receives wallet sync requests. Plover never scans through multiple nodes in parallel or silently switches nodes during a scan. To choose a specific node instead, select a v3 `.onion` address manually in the connection settings before opening the wallet.

After a successful login with automatic Tor selection, close and reopen Plover. It remembers that choice for that wallet. Launching Plover alone makes no Tor connection. Node checks start when you request an unlock or start a locked scan.

## Test the lock behavior

Use a fresh, full Stagenet wallet. Choose **Sync over Tor** or your own local node. In **Settings → Privacy**, the defaults are **Never** for inactivity locking, **Lock on minimize** off and **Keep syncing while locked** on.

**View-only Overview stays visible.** With no inactivity timer, eligible online wallets switch to a live, view-only Overview after five idle minutes. For eligible Tor wallets at least 720 blocks below a known or estimated target, Plover enters this mode before the first batch of blocks. Spending requires unlocking again. Anyone looking at the screen can still see wallet information.

**Locking hides wallet details.** Set an inactivity timer to lock even while scanning. Enable **Lock on minimize** if you want minimizing the window to lock it. Locking macOS, switching users, sleeping the Mac or pressing **⌘L** hides wallet details immediately.

* To hide wallet details from the start, check **Start sync locked** on the login screen. Enter your password and click **Start sync** or choose **Start sync with Keychain**. This option is for full online wallets with **Keep syncing while locked** enabled.
* On eligible wallets, the lock screen shows scan progress. Continued scanning uses the private view key, and the node can still observe traffic.
* Try unlocking during a scan. Plover may wait for the current batch of blocks to finish. Scan progress stays visible while you wait. When **Cancel unlock** appears, select it or press **Esc** to keep the wallet locked and continue scanning.
* **⇧⌘L** or **Stop sync and close wallet** ends the session and stops the scanner. Use this option before leaving the Mac if you want all scanning to stop.

Offline spending wallets and spending wallets without background sync close after five idle minutes by default. If you enable background scanning in Settings, reopen the wallet online to prepare it.

See the [privacy model](../SECURITY.md) for the limits of local protection and network privacy.

## Review the source

Use the exact source commit linked from the release. Review [Monero staging](../scripts/prepare-monero.sh), [Tor staging](../scripts/prepare-tor.sh), [app packaging](../scripts/build.sh), [DMG packaging](../scripts/dmg.sh), [release automation](../scripts/release-macos.sh) and [third-party notices](../ThirdParty/). The release workflow requires a private repository and stages a draft. It calculates the published digest after attaching the notarization ticket, which changes the DMG.

[Build from source](../README.md#build-on-macos) and run the [test commands](../README.md#verification). Use the original verified staging files for comparisons with upstream hashes. Packaging replaces code signatures, and the final signed image is not byte-for-byte reproducible.

## Before public distribution

* Verify the downloaded final assets on a clean user account and the oldest supported macOS. Exercise real Mac authentication, locked Keychain, automatic and manual Tor selection, unavailable Tor, background scanning, full close and interrupted sync.
* Arrange independent review of recovery, local authentication, Keychain access, payment review, signing, background sync and subprocess isolation. Publish the exact revision, scope and unresolved issues.
* Confirm the upstream notices and corresponding sources, establish a private security-reporting channel and review the release links. Follow the [Pages guide](PAGES.md) after approval.
