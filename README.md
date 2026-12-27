# Plover

Plover is a native Monero wallet for Apple Silicon Macs. It uses SwiftUI for the interface, Monero's wallet engine for spending and synchronization, and a bundled Tor client for remote connections. A small Blood tool builds the offline node and restore-date catalog from Feather.

**0.1.6 is an unaudited alpha. Use a new, disposable Stagenet wallet.** Mainnet is enabled. Keep real funds and existing recovery words out of this build. [Verify the release](docs/VERIFY.md) and read the [privacy model](SECURITY.md) before testing.

## System requirements

* Apple silicon (arm64) and macOS 14 Sonoma or later. The binary targets 14.0. Tests have run on macOS 26 in GitHub Actions and locally on macOS 27.3.1. No Intel build.
* The installed app takes about 42 MiB. Allow additional space for wallet history, Tor state and any exports. A local blockchain is optional and needs its own storage.
* The Mac must provide the system security frameworks, libcurl, `/usr/bin/openssl` and `/usr/bin/sandbox-exec`. If isolation cannot start, the wallet cannot unlock. No Homebrew packages or separate Tor installation are needed to run the app.
* Sync requires internet access that permits Tor, or your own Monero node on this Mac. Setup and recovery run offline. Set up Mac authentication for sending, revealing keys and optional Keychain unlock. Touch ID is optional.

![Plover welcome screen](docs/welcome.png)

## First use

1. A new installation starts on **Stagenet**, which has no monetary value. Check the network shown at the top right before creating or restoring a wallet. The network menu offers **Offline**, **Tor**, or **Local node**.
2. Create a wallet with a unique password. Plover accepts any nonempty password without a null character. Short passwords give little protection against guessing. Write down the 25 words in order, check the requested words, and keep the backup offline. Wallet names appear in local filenames.
3. Unlock with **Sync over Tor** for remote sync, or **Offline** for saved balances. Plover connects to a v3 onion node through its own Tor client. The local-node option only reaches a selected port on 127.0.0.1. After a successful login with automatic Tor, Plover selects it again for that wallet on this Mac. No connection starts until you choose to open or scan. Choosing Offline, a manual node or a local node clears this preference. Saving the password in the local Mac Keychain is optional. You can remove it in Settings.
4. Watch **Overview** for the scan height, node head, blocks left and estimated time. Wait for sync before sharing an address. Use a new subaddress per payer in **Receive**. Copying an unlabelled address or request reserves it locally. Choose **Mark shared** after showing its QR code. **All** includes primary and used addresses.
5. Verify every recipient, net amount and fee before confirming a payment. An interrupted submission can still succeed. Check the transaction ID before retrying.

### Sync and lock

**Open a wallet online, then lock your Mac.** Leave Plover running and the laptop lid open. With the default settings, Plover hides the wallet and keeps scanning on the same connection. You can lock the Mac as soon as you submit the wallet password. A successful login then finishes with the wallet hidden. With Keychain, complete Mac authentication first. To hide the wallet from the start, select **Start sync locked** at login.

**⌘L** locks Plover without locking the Mac. During the switch to view-only scanning, **Wallet hidden** means Plover is still waiting for Monero to drop spending access. **Wallet locked** shows scan progress and **Caught up with node** when the local height matches a recent report. A remote node can be behind or give an incorrect height. **⇧⌘L** stops the scan and closes the wallet. Offline wallets and wallets in the middle of sensitive actions close on lock. If Monero cannot switch to background sync in time, Plover closes the wallet. See the [lock timing and memory limits](SECURITY.md#background-sync-and-locking).

In **Settings → Background sync**, both options are on by default.

* **Keep syncing while locked** lets Monero scan with the private view key. Turning it off closes the wallet on each lock. Turning it off during view-only scanning asks you to confirm closing the wallet now.
* **Prevent idle sleep while catching up** asks macOS to keep the Mac awake while the display can sleep. This uses more battery. Plover releases the request when it reaches the node’s reported height or goes ten minutes without advancing locally. It can keep scanning new blocks while the Mac is awake. Closing the lid, choosing Sleep or losing the network can interrupt progress.

**Lock after inactivity** defaults to **Never** and **Lock on minimize** is off by default. If you previously set a timer, your choice stays in effect. With Never, an eligible online spending wallet switches to view-only after five idle minutes. Anyone at the unlocked Mac can see the dashboard. Offline spending wallets, busy operations and wallets without background sync close after five idle minutes instead. Set an inactivity timer in **Settings → Privacy** if you want the screen to hide automatically.

For a long catch-up over Tor, Plover can start in view-only mode before the first download. You can check incoming payments, switch accounts, search activity and open **Settings** without interrupting the scan. The **estimated balance** can include spent funds. Choose **Unlock wallet controls** to manage passwords, keys, payment approval or rescans.

Restoring full wallet access can take minutes if Monero is downloading a batch of blocks over Tor. **Cancel unlock** or **Esc** returns you to the previous screen without restoring spending access. Scanning continues. The button disappears once Monero begins checking the password and merging payments. To see the last saved balances without waiting for a slow node, press **⇧⌘L**, then choose **Offline** and unlock again. The next scan may repeat work since the last save.

Press **⇧⌘H** to conceal amounts, **⌘R** to refresh, and **⌘1** through **⌘5** for the first five pages. **⌘,** opens settings.

### Payment approval

In **Settings → Privacy → Payment approval**, the default **Allow recent Mac authentication** lets you confirm one payment within two minutes of a Keychain unlock without a second Mac prompt. A password unlock alone does not qualify. Choose **Mac authentication every time** to require a fresh prompt for each payment.

**Allow any recent wallet unlock** also accepts a wallet password. Enabling it requires Mac authentication. Anyone with access to the open wallet during that window can confirm a payment. The two minutes start at authentication, including time spent waiting for the node. Locking or changing this setting clears the approval. The same policy applies to offline signing and submission of a signed file. Always review the payment details or signed file fingerprint before confirming.

## Wallet features

| Area | Included |
| --- | --- |
| Recovery | 24- or 25-word Monero mnemonics, unencrypted 16-word Feather Polyseed, optional seed offset, primary address with private keys, and view-only wallets |
| Accounts | Separate accounts, ten unassigned receiving subaddresses per account, local labels, contacts and notes |
| Payments | Monero URIs, QR camera or local image input, multiple destinations, fee tiers, fee subtraction, source subaddress selection, reviewed transactions and Mac authentication |
| Activity | Search, direction filters, confirmations, transaction IDs, local transaction notes, local CSV export and blockchain rescan |
| Advanced | Freeze or thaw unspent outputs, sign and verify messages, generate and check payment and spend proofs, and offline file signing |
| Privacy | No analytics, price feeds, update requests, public DNS aliases or direct remote node mode. Automatic view-only sync, locking with macOS, optional inactivity and minimize locks |

![Plover scan display using simulated progress on a disposable wallet](docs/overview.png)

**Automatic Tor selection** checks the public status of up to three randomly ordered bundled onions, one at a time, before opening the wallet. Each gets up to ten seconds. Plover uses the first responsive node that reports being synced on your network. Only that node gets wallet requests. A quick status reply does not predict sustained block download speed. Open **Connection → Tor → Manual** to use one specific onion without the preliminary checks.

Monero reports scanned height between batches. After 45 seconds without a new height, the ETA disappears. **Loading blocks** and **Waiting for progress** can both appear during a slow download. If the height stays unchanged, use **Change node…** on Overview or click the connection at the bottom of the sidebar. Select **Automatic → Try another node**, then unlock again. Plover skips the previous endpoint and resumes from the last saved checkpoint. Your Mac may repeat recent work. Large restores over Tor can be slow even on a responsive node.

The progress bar covers the current scan. The ETA uses recent scan speed and ignores the first jump over pre-restore blocks. It warms up over several height samples, disappears on stalls and can change as block sizes or Tor performance vary. During initial header download a provisional target may be shown as **estimated**. It uses the latest bundled checkpoint, the local clock and two minutes per block. The selected node’s reported head replaces this estimate as soon as available. The node can be behind or wrong. Change nodes from the connection menu if necessary. Plover does not ask another server to verify the height.

### Recovery from Feather

Keep the original backup. Choose the network first. Enter a restore height or date **before** the first payment. An empty height uses the embedded birthday for Polyseed or scans from genesis for a classic phrase. A height that is too high can hide payments. A different seed offset produces a different wallet. Compare the primary address with a known address before use. The password used to encrypt the local wallet is separate from the seed offset.

Plover derives an equivalent 25-word Monero mnemonic for a recovered Polyseed. An exported mnemonic already incorporates any applied offset. Leave the offset field empty when restoring the export. When using the original words, enter the original offset. The original words, offset, labels and contacts cannot be reconstructed from that mnemonic. Original Feather files are never modified. Do not copy a live wallet's files between running wallet apps.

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

The optional `scripts/check-interface.sh --tor` contacts Tor and a real mainnet onion node using a fresh disposable wallet and the signed helpers. It never broadcasts a payment. Use `--onion-restore` to exercise offline recovery and subsequent online scanning through a second catalog onion using a disposable seed. This test starts at a fixed recent checkpoint and can get slower over time. Use `--automatic-tor` to test automatic selection on a disposable mainnet restore and add `--switch-node` to test switching after closing the first session. Use `--automatic-tor --mac-lock` to invoke the Mac lock handler, wait for a disposable restore to reach the reported tip while hidden, and verify that idle sleep prevention ends before unlocking. Use `--automatic-tor --start-locked` to check that a locked wallet scans blocks and unlocks on the same Tor session. Use `--stage-tor` to check Stagenet with a new disposable wallet. Pass `--preview` to render the interface from disposable stagenet data in `.build`. The preview images may include test addresses.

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
