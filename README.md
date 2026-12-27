# Plover

Plover is a native Monero wallet for Apple Silicon Macs. It uses SwiftUI for the interface, Monero's wallet engine for spending and synchronization, and a bundled Tor client for remote connections. A small Blood tool builds the offline node and restore-date catalog from Feather.

**0.1.7 is an unaudited alpha. Use a new, disposable Stagenet wallet.** Mainnet is enabled. Keep real funds and existing recovery words out of this build. [Verify the release](docs/VERIFY.md) and read the [privacy model](SECURITY.md) before testing.

## System requirements

* Apple silicon (arm64) and macOS 14 Sonoma or later. The binary targets 14.0. Tests have run on macOS 26 in GitHub Actions and locally on macOS 27.3.1. No Intel build.
* The installed app takes about 42 MiB. Allow additional space for wallet history, Tor state and any exports. A local blockchain is optional and needs its own storage.
* The Mac must provide the system security frameworks, libcurl, `/usr/bin/openssl` and `/usr/bin/sandbox-exec`. If isolation cannot start, the wallet cannot unlock. No Homebrew packages or separate Tor installation are needed to run the app.
* Sync requires internet access that permits Tor, or your own Monero node on this Mac. Setup and recovery run offline. Mac authentication is required to reveal wallet secrets or unlock using Keychain. Touch ID is optional.

![Plover welcome screen](docs/welcome.png)

## First use

1. A new installation starts on **Stagenet**, which has no monetary value. Check the network shown at the top right before creating or restoring a wallet. The network menu offers **Offline**, **Tor**, or **Local node**.
2. Create a wallet with a unique password. Plover accepts any nonempty password without a null character. Short passwords give little protection against guessing. Write down the 25 words in order, check the requested words, and keep the backup offline. Wallet names appear in local filenames.
3. Choose **Sync over Tor** or your own local node, then unlock once. **Offline** shows saved balances. Plover remembers automatic Tor for that wallet after a successful login. Launching the app alone starts no connection. You can save the password in this Mac’s Keychain.
4. Wait for sync before sharing a receiving address. Use a fresh subaddress per payer in **Receive**. Copying reserves an unlabelled address. Choose **Mark shared** after showing a QR code. **Manage addresses → All** includes primary and used addresses.
5. In **Send**, check each recipient, amount and fee before **Confirm and send**. Open **Advanced** in the payment form for additional recipients, fees and source addresses. An interrupted payment may have reached the network. Check its status before retrying.

### One unlock

Opening a full wallet enables viewing and signing together. You can open every page, including Settings, during a long scan. Sending still needs a successful sync. Imported watch-only wallets have no spend key.

**Anyone at an unlocked spending wallet can approve payments.** Sending, signing offline and submitting a signed file require review and confirmation without another password or Mac authentication prompt. This also applies if you previously chose to authenticate every payment. Revealing a wallet secret or retrieving a password from Keychain still requires Mac authentication.

**Settings → Privacy → Lock after inactivity** defaults to **Never**. The wallet stays unlocked even when minimized. Choose a timer if you want it to lock automatically. A previously selected timer still applies.

### Sync while locked

Open a wallet online and press **⌘L** or lock your Mac. Leave Plover running and the lid open. By default, the wallet hides and Monero keeps scanning with the view key. Choose **Start sync locked** at login to keep details hidden from the start.

* **Wallet hidden** means Monero may still hold spending access during the transition. **Wallet locked** shows progress. **Caught up with node** means the local height matches a recent node report.
* A slow block download can delay unlocking. **Cancel unlock** or **Esc**, when available, keeps scanning with the wallet locked.
* **⇧⌘L** stops sync and closes the wallet. Offline wallets, busy operations and failed transitions can also close the wallet on lock. See [lock timing and memory limits](SECURITY.md#background-sync-and-locking).

In **Settings → Background sync**, both options default to on. Disable **Keep syncing while locked** to close the wallet on every lock. **Prevent idle sleep while catching up** lets the display sleep while keeping the Mac awake. This uses battery until the wallet catches up or goes ten minutes without local progress. Closing the lid, choosing Sleep or losing the network can interrupt scanning.

Press **⇧⌘H** to conceal amounts, **⌘R** to refresh, **⌘1** through **⌘3** for the first three pages and **⌘,** to open Settings.

## Wallet features

| Area | Included |
| --- | --- |
| Recovery | 24- or 25-word Monero mnemonics, unencrypted 16-word Feather Polyseed, optional seed offset, primary address with private keys, and view-only wallets |
| Accounts | Separate accounts, ten unassigned receiving subaddresses per account, local labels and transaction notes |
| Payments | Monero URIs, QR camera or local image input, multiple destinations, fee tiers, fee subtraction, source subaddress selection, transaction review and confirmation |
| Activity | Search, direction filters, confirmations, transaction IDs, local transaction notes, local CSV export and blockchain rescan |
| Advanced | Expand the sidebar section for **Outputs**, **Offline signing** and **Proofs**, including message signing and verification |
| Privacy | No analytics, price feeds, update requests, public DNS aliases or direct remote node mode. Locked background sync, locking with macOS and optional inactivity timers |

Plover no longer includes Contacts. Existing address book entries stay in the wallet files.

![Plover scan display using simulated progress on a disposable wallet](docs/overview.png)

### Choosing a Tor node

**Automatic** compares up to three random onion nodes in parallel. It checks their public status over Tor and prefers the fastest valid repeat reply after circuit setup. A fast reply does not guarantee fast block downloads. Only the selected node receives wallet requests. Each candidate can see when it was checked. **Manual** uses your chosen onion without the comparison.

If a node feels slow, choose **Switch node** in **Overview** or **Settings**. Plover compares a fresh sample excluding the current node. It keeps the wallet and Tor session open without another password. Monero may need to finish a block download before switching.

In manual mode, choose **Connection → Automatic → Switch node** to compare alternatives. Plover never changes nodes on its own during a scan. Read about the [privacy trade-offs](SECURITY.md#choosing-a-tor-node).

**Overview** shows the scanned height, node height, remaining blocks and an ETA based on recent progress. Until the first node report, the target may be an offline estimate. Monero reports progress between batches, so a slow download can leave the height unchanged. The ETA disappears after 45 seconds without progress. A node can report an incorrect height.

### Recovery from Feather

Keep the original backup. Choose the network first. Enter a restore height or date **before** the first payment. An empty height uses the embedded birthday for Polyseed or scans from genesis for a classic phrase. A height that is too high can hide payments. A different seed offset produces a different wallet. Compare the primary address with a known address before use. The password used to encrypt the local wallet is separate from the seed offset.

Plover derives an equivalent 25-word Monero mnemonic for a recovered Polyseed. An exported mnemonic already incorporates any applied offset. Leave the offset field empty when restoring the export. When using the original words, enter the original offset. The original words, offset and local labels cannot be reconstructed from that mnemonic. Original Feather files are never modified. Do not copy a live wallet's files between running wallet apps.

### Offline signing

Prepare a payment in a synchronized view-only wallet, move the unsigned transaction file to a separate offline Mac, and inspect the recipient, fee and change in the matching spending wallet. Sign only after verifying the full details. Return the signed file to the view-only Mac. Check the signer's SHA-256 fingerprint through a separate trusted channel before submission. Both files contain sensitive wallet information. This workflow accepts one recipient and native encrypted Monero v5 files up to 16 MiB. View-only balances can miss earlier spends.

### Differences from Feather

This is an independent project. [Feather's comparison](https://docs.featherwallet.org/guides/features) covers features beyond this release. There is no Ledger or Trezor integration, 14-word legacy recovery, password-encrypted Polyseed import, direct wallet-file migration, animated QR signing, multi-node broadcast, individual output sweeps, I2P, or simultaneous wallet sessions. Fiat lookup and background update checks are deliberately absent. Full-chain recovery over Tor can take a long time. There is no measured speed or privacy guarantee against Feather.

## Build on macOS

Use an Apple Silicon Mac with Swift 6, Xcode Command Line Tools and Sequoia's `sq`. The deployment target is macOS 14. Local development used macOS 27.3.1 with Swift 6.4.4. Older systems are unverified. Blood is optional for normal builds.

```sh
brew install sequoia-sq
scripts/build.sh
open dist/Plover.app
```

The build stages verified Apple Silicon components in `.cache/runtime/bin`, packages only the required binaries, generates the icon from the Swift drawing and signs the nested helpers and application. Local builds use ad hoc signing unless `SIGN_IDENTITY` names a signing identity in your keychain. Ad hoc builds retain the verified local Tor signature so it can load libevent. Developer ID builds sign all helpers with the hardened runtime. The build does not notarize or install anything into Applications. Run the app bundle, since a bare Swift executable lacks the bundled runtime.

### Verification

```sh
scripts/prepare-runtime.sh
swift run WalletChecks
scripts/check-interface.sh
python3 Tests/GuardianChecks.py
python3 Tests/NodeInfoChecks.py
scripts/check-keychain.sh
codesign --verify --deep --strict --verbose=2 dist/Plover.app
```

The standard checks use isolated wallets and loopback sockets. A local test node holds a request open across an unlock, a cancellation and another lock, then releases it so the same session can resume. The optional Keychain check adds and removes a single disposable item and simulates the authentication decision. It does not exercise a physical Touch ID sensor. The interface check needs an existing app bundle. To add an isolated mining and spending test, run the following commands.

```sh
scripts/prepare-monero.sh --test-daemon
swift run WalletChecks --regtest
scripts/check-interface.sh --locked-catch-up
```

The regtest uses a dedicated offline fake chain, generated test funds and a test-only wrapper for its different fork schedule. It covers fee review, duplicate relay rejection, output freezing, receipts, change, proofs and the two-wallet offline signing flow. It also confirms that a locked wallet keeps scanning new blocks, rejects spending and invalidates previously reviewed drafts. The test daemon is never bundled.

The [locked catch-up test](Tests/LockedCatchUp.swift) invokes Plover’s Mac lock handler with a disposable wallet and a local test chain. It checks the macOS sleep assertion, hidden wallet data, restricted reads and spending, progress to the node’s tip, release of the assertion, and later blocks on the same session. The computer itself stays unlocked. See the [manual lock checks](docs/VERIFY.md#test-the-lock-behavior) for an actual Mac screen lock.

The optional `scripts/check-interface.sh --tor` contacts Tor and a real mainnet onion node using a fresh disposable wallet and the signed helpers. It never broadcasts a payment. Use `--onion-restore` to exercise offline recovery and subsequent online scanning through a second catalog onion using a disposable seed. This test starts at a fixed recent checkpoint and can get slower over time. Use `--automatic-tor` to test automatic selection on a disposable mainnet restore and add `--switch-node` to test switching in the same session. Use `--automatic-tor --mac-lock` to invoke the Mac lock handler, wait for a disposable restore to reach the reported tip while hidden, and verify that idle sleep prevention ends before unlocking. Use `--automatic-tor --start-locked` to check that a locked wallet scans blocks and unlocks on the same Tor session. Use `--stage-tor` to check Stagenet with a new disposable wallet. Pass `--preview` to render the interface from disposable stagenet data in `.build`. The preview images may include test addresses.

### Blood and upstream sources

[Blood](https://github.com/anomalyco/blood) 0.0.23 compiles the catalog generator. To regenerate the checked-in Swift data, use `scripts/update-catalog.sh` with Blood on PATH. The script checks the pinned [Feather revision](https://github.com/feather-wallet/feather/tree/91e7a9a1aa85ff82a9ac1ac7b12501c3e116779d), filters the snapshot to onion nodes, and reduces the restore-height tables to conservative checkpoints. Normal wallet operation does not run Blood or fetch lists from GitHub.

* [Swift wallet engine and transport](Sources/WalletKit) implement a limited interface to [Monero wallet RPC](https://docs.getmonero.org/rpc-library/wallet-rpc/).
* [SwiftUI application](Sources/Plover) owns presentation, session state and user confirmation.
* [Seed bridge](Sources/SeedBridge) wraps the Polyseed revision used by Feather with system normalization and CommonCrypto.
* [Third-party notices](ThirdParty) identify the upstream source releases, licenses and verification material. Build scripts pin both hashes and signing keys. Verify the fingerprints independently before trusting a checkout.

## Distribution

The [manual GitHub workflow](.github/workflows/release.yml) runs from the private repository’s main branch. Its default dry run uses only ad hoc signatures. A signed run uses the restricted `macos-release` environment after the test job passes. It signs with Developer ID, submits the DMG to Apple, staples the ticket, checks Gatekeeper and creates a draft prerelease. The draft remains private for review. See [release instructions](docs/RELEASING.md).

See the [verification and release guide](docs/VERIFY.md) and [Pages setup](docs/PAGES.md). The [static site](docs/index.html) is self-contained.

## License

Plover is licensed under [GPL-3.0-only](LICENSE). Upstream components retain their own licenses. Plover is independent of the Feather, Monero, Tor and Blood projects.
