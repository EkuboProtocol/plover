# Plover

Plover is a native Monero wallet for Apple Silicon Macs. It uses SwiftUI for the interface, Monero's wallet engine for spending and synchronization, and a bundled Tor client for remote connections. A small Blood tool builds the offline node and restore-date catalog from Feather.

**0.1.0 is an unaudited development release.** Mainnet is enabled. Use Stagenet or disposable wallets for evaluation. An independent review is needed before trusting this release with funds. Read the [privacy model](SECURITY.md) before using it.

![Plover welcome screen](docs/welcome.png)

## First use

1. Open the network menu at the top right. Choose **Stagenet** to test without monetary value. Select **Offline**, **Tor**, or **Local node**.
2. Create a wallet with a unique password. Write down the 25 words in order, check the requested words, and keep the backup offline. Wallet names appear in local filenames.
3. Unlock the wallet. A remote connection always uses a v3 onion node through Tor. A local connection only reaches the selected port on 127.0.0.1. After relaunch, existing wallets start in Offline mode. The network menu lets you opt back in. Switching wallets also resets the connection to Offline.
4. Use **Receive** for a new subaddress and optional payment QR code. Check **Overview** for the last scan time. If sync stalls, lock and choose another onion node, or run your own local node.
5. Verify every recipient, net amount and fee before confirming a payment. An interrupted submission can still succeed. Check the transaction ID before retrying.

Press **⌘L** to lock, **⇧⌘H** to conceal amounts, **⌘R** to refresh, and **⌘1** through **⌘5** for the first five pages. **⌘,** opens settings.

## Wallet features

| Area | Included |
| --- | --- |
| Recovery | Monero mnemonics, unencrypted 16-word Feather Polyseed, optional seed offset, primary address with private keys, and view-only wallets |
| Accounts | Separate accounts and labeled subaddresses, new unused receiving address, local contacts and notes |
| Payments | Monero URIs, QR camera or local image input, multiple destinations, fee tiers, fee subtraction, source subaddress selection, reviewed transactions and Mac authentication |
| Activity | Search, direction filters, confirmations, transaction IDs, local transaction notes, local CSV export and blockchain rescan |
| Advanced | Freeze or thaw unspent outputs, sign and verify messages, generate and check payment and spend proofs, and offline file signing |
| Privacy | No analytics, price feeds, update requests, public DNS aliases or direct remote node mode. Automatic lock on inactivity, screen lock, sleep and optionally minimize |

![Plover activity screen using a disposable offline wallet](docs/overview.png)

### Recovery from Feather

Keep the original backup. Choose the network first. Enter a restore height or date **before** the first payment. An empty height uses the embedded birthday for Polyseed or scans from genesis for a classic phrase. A height that is too high can hide payments. A different seed offset produces a different wallet. Compare the primary address with a known address before use. The password used to encrypt the local wallet is separate from the seed offset.

Plover derives the equivalent Monero mnemonic for a recovered Polyseed. The original words, offset, labels and contacts cannot be reconstructed from that mnemonic. Original Feather files are never modified. Do not copy a live wallet's files between running wallet apps.

### Offline signing

Prepare a payment in a synchronized view-only wallet, move the unsigned transaction file to a separate offline Mac, and inspect the recipient, fee and change in the matching spending wallet. Sign only after verifying the full details. Return the signed file to the view-only Mac. Check the signer's SHA-256 fingerprint through a separate trusted channel before submission. Both files contain sensitive wallet information. This workflow accepts one recipient and native encrypted Monero v5 files up to 16 MiB. View-only balances can miss earlier spends.

### Differences from Feather

This is an independent project. [Feather's comparison](https://docs.featherwallet.org/guides/features) covers features beyond this release. There is no Ledger or Trezor integration, 14-word legacy recovery, password-encrypted Polyseed import, direct wallet-file migration, animated QR signing, multi-node broadcast, individual output sweeps, I2P, or simultaneous wallet sessions. Fiat lookup and background update checks are deliberately absent. Full-chain recovery over Tor can take a long time. There is no measured speed or privacy guarantee against Feather.

## Build on macOS

Use an Apple Silicon Mac with Swift 6, Xcode Command Line Tools and Sequoia's `sq`. The deployment target is macOS 14. The development build was tested on macOS 27.3.1 with Swift 6.4.4. Older systems are unverified. Blood is optional for normal builds.

```sh
brew install sequoia-sq
scripts/build.sh
open dist/Plover.app
```

The build stages verified Apple Silicon components in `.cache/runtime/bin`, packages only the required binaries, generates the icon from the Swift drawing and signs the nested helpers and application. Local builds use ad hoc signing unless `SIGN_IDENTITY` names a signing identity in your keychain. The build does not notarize or install anything into Applications. Run the app bundle, since a bare Swift executable lacks the bundled runtime.

### Verification

```sh
scripts/prepare-runtime.sh
swift run WalletChecks
scripts/check-interface.sh
codesign --verify --deep --strict --verbose=2 dist/Plover.app
```

The standard checks use isolated wallets and loopback sockets. The interface check needs an existing app bundle. To add an isolated mining and spending test, run the following commands.

```sh
scripts/prepare-monero.sh --test-daemon
swift run WalletChecks --regtest
```

The regtest uses a dedicated offline fake chain, generated test funds and a test-only wrapper for its different fork schedule. It covers fee review, duplicate relay rejection, output freezing, receipts, change, proofs and the two-wallet offline signing flow. The test daemon is never bundled.

The optional `scripts/check-interface.sh --tor` contacts Tor and a real mainnet onion node using a fresh disposable wallet and the signed helpers. It never broadcasts a payment. Use `--onion-restore` to exercise offline recovery and subsequent online scanning through a second catalog onion using a disposable seed. This test starts at a fixed recent checkpoint and can get slower over time. Pass `--preview` to render the interface from disposable stagenet data in `.build`. The preview images may include test addresses.

### Blood and upstream sources

[Blood](https://github.com/anomalyco/blood) 0.0.23 compiles the catalog generator. To regenerate the checked-in Swift data, use `scripts/update-catalog.sh` with Blood on PATH. The script checks the pinned [Feather revision](https://github.com/feather-wallet/feather/tree/91e7a9a1aa85ff82a9ac1ac7b12501c3e116779d), filters the snapshot to onion nodes, and reduces the restore-height tables to conservative checkpoints. Normal wallet operation does not run Blood or fetch lists from GitHub.

* [Swift wallet engine and transport](Sources/WalletKit) implement a limited interface to [Monero wallet RPC](https://docs.getmonero.org/rpc-library/wallet-rpc/).
* [SwiftUI application](Sources/Plover) owns presentation, session state and user confirmation.
* [Seed bridge](Sources/SeedBridge) wraps the Polyseed revision used by Feather with system normalization and CommonCrypto.
* [Third-party notices](ThirdParty) identify the upstream source releases, licenses and verification material. Build scripts pin both hashes and signing keys. Verify the fingerprints independently before trusting a checkout.

## License

Plover is licensed under [GPL-3.0-only](LICENSE). Upstream components retain their own licenses. Plover is independent of the Feather, Monero, Tor and Blood projects.
