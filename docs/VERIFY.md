# Verify Plover 0.1.8 alpha

**Use a new, disposable Stagenet wallet.** Mainnet is enabled. Never enter a real seed, import a funded wallet or send real money. Plover has had no independent security audit. Signing and notarization do not establish that the wallet is safe for funds or that the binary matches the source.

This guide covers the Developer ID release for Apple silicon Macs running macOS 14 or later. See [system requirements and tested versions](../README.md#system-requirements). For older downloads, follow the guide for [0.1.7](https://github.com/moodysalem/plover/blob/v0.1.7/docs/VERIFY.md), [0.1.6](https://github.com/moodysalem/plover/blob/v0.1.6/docs/VERIFY.md), [0.1.5](https://github.com/moodysalem/plover/blob/v0.1.5/docs/VERIFY.md), [0.1.4](https://github.com/moodysalem/plover/blob/v0.1.4/docs/VERIFY.md), [0.1.3](https://github.com/moodysalem/plover/blob/v0.1.3/docs/VERIFY.md), [0.1.2](https://github.com/moodysalem/plover/blob/v0.1.2/docs/VERIFY.md) or the [0.1.1 development build](VERIFY-0.1.1.md).

## Expected release

| Item | Expected value |
| --- | --- |
| Disk image | `Plover-0.1.8-arm64.dmg` |
| Image digest | SHA-256 in the [release notes](https://github.com/moodysalem/plover/releases/tag/v0.1.8) and the attached `SHA256SUMS` file |
| App identifier | `com.moodysalem.Plover` |
| Bundle version | `9` |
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
image=Plover-0.1.8-arm64.dmg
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
image=Plover-0.1.8-arm64.dmg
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
[[ "$(plutil -extract CFBundleShortVersionString raw "$plist")" == 0.1.8 ]]
[[ "$(plutil -extract CFBundleVersion raw "$plist")" == 9 ]]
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

Create a disposable Stagenet wallet offline. Choose **Tor → Automatic** before opening it. Plover compares up to three random onion nodes in parallel and times a repeat status request to estimate latency. Each candidate can see the timing of its requests. Probes carry no wallet details. Only the selected node receives wallet sync requests. A quick status reply does not guarantee a fast scan.

1. In **Settings**, note the onion address and choose **Switch node**. A successful switch should show a different onion without closing the wallet or asking for another password. The change may wait for a block download. If no candidate qualifies, the existing node should remain selected.
2. Close and reopen Plover. Automatic Tor should still be selected for the same wallet. The app should wait for you to open the wallet or start a locked scan before connecting.
3. Use **Manual** to select a specific onion without comparison requests. Plover does not silently switch nodes. To compare alternatives, explicitly select **Automatic** in the connection settings.

See the [selection algorithm and privacy limits](../SECURITY.md#choosing-a-tor-node).

## Test the lock behavior

Use a fresh, full Stagenet wallet. Choose **Sync over Tor** or your own local node. Keep Plover running and the laptop lid open. For a visible catch-up test, use a disposable wallet that has blocks left to scan.

1. Open **Settings → Background sync**. Both **Keep syncing while locked** and **Prevent idle sleep while catching up** default to on. In **Settings → Privacy**, the default inactivity timer is **Never**. A previously chosen timer still applies.
2. From **Overview**, note the current height and remaining blocks. Press **⌘L** while blocks are downloading. Check that the wallet name, amounts, history and exact heights are hidden and the lock screen shows progress. You may briefly see **Wallet hidden** before **Wallet locked**. While Monero switches to view-only mode, its engine can still hold the spend key. Plover revokes ordinary wallet requests and waits up to 120 seconds for a busy refresh or three seconds otherwise. A failed switch closes the wallet.
3. Lock macOS and let the display sleep. After allowing time for blocks to download, sign back in to the Mac. The wallet should still be locked. Look for progress or **Caught up with node**. Unlock Plover and compare the scanned height with the node’s report. A node can report an incorrect height.
4. Repeat with **Start sync locked** at login. Also try locking macOS immediately after authenticating during a normal online login. A successful login should finish with wallet details hidden in both cases.
5. Try unlocking during a download. When **Cancel unlock** is available, select it or press **Esc**. The wallet should stay locked and continue scanning. A slow node can delay the return to full access.
6. Press **⇧⌘L** or choose **Stop sync and close wallet**. The session should end. Offline wallets close on lock. Imported watch-only wallets also support locked scans. Reopen the wallet online after enabling background sync in Settings.

The idle sleep request uses additional battery power and ends when the local scan reaches the reported head, the wallet closes or ten minutes pass without a local height increase. Actual system sleep, closing the lid or a lost connection can interrupt scanning. The [automated check](../README.md#verification) uses `scripts/check-interface.sh --locked-catch-up` to exercise the app’s lock handler, inspect macOS power assertions and verify catch-up on an isolated test chain. It leaves the Mac itself unlocked.

### Check one-unlock access

* Open a full wallet with **Never** selected. During catch-up, switch between pages and open **Settings**. No page should ask for a second unlock. Sending still needs a successful sync.
* In **Receive**, select a subaddress from the visible list and copy it. Confirm that the label and usage stay unchanged.
* Minimize the window, wait five minutes and bring it back. If macOS stayed unlocked and the display stayed awake, the wallet should still have spending access. Set a short inactivity timer and wait again. Wallet details should now disappear and the online scan should continue.
* With disposable test funds only, review the recipient, amount and fee. Confirming a payment no longer asks for another password or Mac authentication. **Anyone using the unlocked wallet can approve payments.**
* Create and restore disposable wallets with the defaults. Each unlock should require Mac authentication. Cancelling it must leave the wallet closed or locked. In Settings, check that you can **Set password** after authenticating and cannot remove the sole generated password.
* Reopen using your chosen password. Cancel **Change password** and check that the current password still works. Viewing a recovery phrase or private key should require Mac authentication and the secret should disappear automatically.

Read the [privacy model](../SECURITY.md#background-sync-and-locking) for the limits of local protection and network privacy.

## Review the source

Use the exact source commit linked from the release. Review [Monero staging](../scripts/prepare-monero.sh), [Tor staging](../scripts/prepare-tor.sh), [app packaging](../scripts/build.sh), [DMG packaging](../scripts/dmg.sh), [release automation](../scripts/release-macos.sh) and [third-party notices](../ThirdParty/). The release workflow requires a private repository and stages a draft. It calculates the published digest after attaching the notarization ticket, which changes the DMG.

[Build from source](../README.md#build-on-macos) and run the [test commands](../README.md#verification). Use the original verified staging files for comparisons with upstream hashes. Packaging replaces code signatures, and the final signed image is not byte-for-byte reproducible.

## Before public distribution

* Verify the downloaded final assets on a clean user account and the oldest supported macOS. Exercise real Mac authentication, locked Keychain, automatic and manual Tor selection, unavailable Tor, background scanning, full close and interrupted sync.
* Arrange independent review of recovery, local authentication, Keychain access, payment review, signing, background sync and subprocess isolation. Publish the exact revision, scope and unresolved issues.
* Confirm the upstream notices and corresponding sources, establish a private security-reporting channel and review the release links. Follow the [Pages guide](PAGES.md) after approval.
