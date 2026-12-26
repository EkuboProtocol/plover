# Verify Plover 0.1.1 alpha

This is a private test build. Use a disposable Stagenet wallet. Never enter real recovery words, import a funded wallet or send real money. There has been no independent security audit. Mainnet remains accessible for testing with empty wallets.

## Compatibility and trust

The app targets macOS 14.0 on Apple silicon. It was tested on macOS 27.3.1, with the bundled arm64 Monero wallet RPC 0.18.5.5 and Tor 0.4.9.18. The deployment target alone does not demonstrate that every earlier macOS version works. See [system requirements](../README.md#system-requirements).

This alpha uses an **Apple Development** signature with hardened runtime on the app and helpers. It has **no Developer ID signature, secure timestamp or Apple notarization**. The macOS distribution assessments with `spctl` rejected the app and DMG on the test Mac. The code signatures and image integrity checks passed. See [Apple’s distribution requirements](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution). Do not disable Gatekeeper, remove quarantine or grant blanket Keychain access to run this build. Developers can [build from source](../README.md#build-on-macos).

The expected bundle identifier is `com.moodysalem.Plover`. The development Team ID is `25NDUU3KKC`. The SHA-256 fingerprint of the development leaf certificate for this build is

```text
AE:B9:EB:39:D0:DA:99:1E:DD:74:7B:84:96:B5:76:CF:43:FA:7F:47:2E:C0:66:5C:B9:2E:F4:79:C9:F2:16:72
```

The expected SHA-256 digest of the 17,133,335-byte alpha image is

```text
2d300a3cdb1a9e962dd50359ea123e5e56acc2bc4e30c9fb041e5eaf6d0a6e3e  Plover-0.1.1-arm64.dmg
```

## Check a downloaded image

Download the DMG and `SHA256SUMS` into an empty folder. Compare the digest and signer fingerprint with values obtained from the maintainer over an independent channel. If a repository is compromised, an attacker can replace the checksum alongside the download. A valid signature alone does not prove that the source matches the build.

In Terminal, from that folder, run the following checks. Stop on any mismatch.

```sh
image=Plover-0.1.1-arm64.dmg
shasum -a 256 "$image"
shasum -a 256 -c SHA256SUMS
hdiutil verify "$image"
codesign --verify --strict --verbose=2 "$image"
codesign -dv --verbose=4 "$image"
```

Mount the image read-only. Use the actual mount path that `hdiutil` prints if the default volume name is already taken. Inspect the app and its helpers before opening anything.

```sh
hdiutil attach -readonly -nobrowse -noautoopen "$image"
app="/Volumes/Plover 0.1.1/Plover.app"
codesign --verify --deep --strict --verbose=2 "$app"
codesign -dv --verbose=4 "$app"
certs=$(mktemp -d)
for file in "$image" "$app" "$app"/Contents/Resources/runtime/bin/*; do
    codesign --verify --strict "$file" || break
    codesign -d --extract-certificates="$certs/leaf-" "$file" || break
    openssl x509 -inform der -in "$certs/leaf-0" -noout -fingerprint -sha256 || break
done
find "$certs" -type f -name 'leaf-*' -delete
rmdir "$certs"
hdiutil detach "/Volumes/Plover 0.1.1"
```

All six checks should show the same leaf fingerprint. The app should contain only four files in its runtime bin directory, `guardian`, `monero-wallet-rpc`, `tor` and `libevent-2.1.7.dylib`.

## Rebuild and inspect

Check out the source revision recorded in the release notes. Review [Monero staging](../scripts/prepare-monero.sh), [Tor staging](../scripts/prepare-tor.sh), [app packaging](../scripts/build.sh), [DMG packaging](../scripts/dmg.sh) and [third-party notices](../ThirdParty/). The build verifies downloaded archives against pinned hashes and upstream OpenPGP material before it extracts the programs. Packaging replaces code signatures, so use the original verified staging files when comparing upstream hashes. Signed artifacts and disk images are not byte-for-byte reproducible.

To package a fresh test build with a local signing identity, set `SIGN_IDENTITY` to the certificate name or fingerprint, then run

```sh
export SIGN_IDENTITY
scripts/build.sh --versioned
export PLOVER_TEST_BUNDLE="$PWD/dist/Plover-0.1.1.app"
scripts/check-interface.sh
scripts/dmg.sh dist/Plover-0.1.1.app
```

The [test commands](../README.md#verification) cover offline recovery, sandbox boundaries, amounts, subaddresses, Keychain storage, Tor routing, head reporting and fake-chain spending. Tests use disposable wallets. A test of the Keychain item lifecycle simulates the authentication decision. It does not confirm every interactive Mac authentication prompt.

## Before public distribution

* Commission an independent review of the recovery bridge, local authentication, Keychain access, payment review, signing and subprocess isolation. Publish the exact reviewed revision, scope and unresolved issues. No V12 review is claimed.
* Confirm the signing identity through an independent channel. Rebuild with a Developer ID Application identity and `SIGN_TIMESTAMP=1`. Pass `--timestamp` to the DMG script. Follow [Apple’s notarization instructions](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution). Staple and validate the ticket, regenerate the checksum for the final image and retest the downloaded artifact with Gatekeeper.
* Verify on the oldest supported macOS version and a clean user account, including real Mac authentication, locked Keychain, unavailable Tor and interrupted sync. Reconfirm bundled version support, upstream notices and corresponding sources.
* Check release links, update the signer and build disclosures, and provide a private security-reporting channel. Follow [the Pages guide](PAGES.md) after approval.
