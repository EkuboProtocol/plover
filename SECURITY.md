# Plover privacy and security

This is an unaudited wallet. The checks in this repository demonstrate specific behaviors with disposable keys. They do not establish anonymity, the absence of information leaks, or the safety of using real funds. Never include recovery words, wallet files, passwords, keys or private transaction data in a bug report.

## Connections

| Choice | Wallet engine network policy |
| --- | --- |
| Offline | A loopback RPC listener with no outbound network rule. Used for every creation and recovery. |
| Tor | One outbound port on loopback, assigned to a private bundled Tor process. The engine uses SOCKS to reach one v3 onion service at a time for sync and broadcast. |

The app gives the engine a numeric loopback bind address, an untrusted daemon setting and disabled DNS. An extra macOS sandbox profile limits the engine's network access. Launch fails if that profile cannot be applied. This depends on macOS continuing to provide `sandbox-exec`. The app itself is not an App Sandbox app. The Tor process must contact the Tor network. It uses its own state directory, retains entry guards across sessions and accepts only onion destinations. A Tor failure never switches to direct remote traffic. The app monitors process liveness and locks on detected process exit.

This policy differs from [Feather's default Tor policy](https://docs.featherwallet.org/guides/tor-support) during initial sync. A remote node can still correlate requests, timing, scan ranges, transaction submissions and proof queries. Switching nodes exposes subsequent wallet requests to another endpoint. Multiple nodes can share an operator. A node can withhold data, give misleading fee estimates or report an incorrect tip. Plover uses upstream Monero's built-in wallet checks. It does not implement every additional [Feather remote-node mitigation](https://docs.featherwallet.org/guides/nodes). A successful scan describes the selected node's view. Tor use itself may be visible to the network operator.

### Choosing a Tor node

**Automatic** samples up to three distinct bundled onions at random. The [selector](Sources/WalletKit/TorNodeSelection.swift) sends a fixed empty JSON object to [Monero’s public status endpoint](https://docs.getmonero.org/rpc-library/monerod-rpc/#get_info) on those nodes concurrently. It times a second request to responsive candidates to estimate latency after circuit setup. The comparison has a shared ten-second budget and ends at most two seconds after the first valid reply, plus time to cancel outstanding requests.

Plover rejects malformed responses, wrong networks and unsuitable sync reports. If two of three heights agree within two blocks and the third is an outlier, it discards that outlier. It prefers the fastest valid repeat, using the first response times for ties or when no repeats finish. These measurements predict neither sustained bandwidth nor trustworthiness. Node claims cannot authorize spending, set a restore height or establish sync completion.

The [transport](Sources/CWalletTransport/Transport.c) restricts sockets to the current loopback Tor proxy, delegates onion resolution to Tor, disables proxy bypass and redirects, and caps replies at 16 KiB. Probes contain no wallet identifiers or scan position. Every candidate can observe request timing. Parallel checks can make timing easier to correlate. Plover keeps no persistent latency history. **Manual** skips these probes, as does Offline mode.

**Switch node** repeats the comparison without the current onion. The [backend](Sources/WalletKit/Backend.swift) keeps the wallet and Tor proxy open. Monero switches between batches. Only one node at a time receives wallet requests. A failed comparison leaves the existing connection in place. If Plover cannot determine whether the endpoint changed, it closes the session. Plover never silently rotates nodes or falls back to a direct connection.

Launching Plover alone starts no connection. Successful automatic Tor login preselects that route for the same wallet and network. Choosing a different route clears this preference. The preference contains no onion address.

## Local data and lock behavior

* Wallets reside under `~/Library/Application Support/Plover.noindex/<network>/Wallets/`. Monero handles password encryption and wallet storage. Wallet names, file sizes, timestamps, Tor state and the existence of wallets are observable on the Mac. The per-wallet view-only flag lives inside the encrypted cache. An absent flag is treated as view-only.
* The [automatic Tor preference](Sources/WalletKit/SyncPreference.swift) is a marker in the vault’s private `.sync` directory. Its name hashes the normalized wallet path. The contents bind the marker to the key file’s identity and timestamps without reading the keys. Missing, invalid or stale markers default to Offline. The marker reveals the existence of a preference to a local observer. Hashing a path does not make a guessable wallet name secret.
* The app stages enrollment in a unique private directory. It publishes only the closed cache and keys. A failed key import cannot replace an existing file. The system may retain traces of generated files in backups, snapshots or crash diagnostics.
* The RPC client uses the system libcurl with proxies and redirects disabled. Each process gets a new Digest password through an anonymous pipe. The app generates its one-time RPC password with Security.framework and an ephemeral P-256 key with CryptoKit. The system OpenSSL tool creates the loopback certificate. The client verifies the certificate and pins the SHA-256 hash of the public key. Startup removes the temporary key and certificate after the RPC handshake. Wallet secrets stay out of command-line arguments. The guardian disables wallet core dumps and terminates the engine when the parent pipe closes.
* During online scans, the [guardian](scripts/guardian.c) reads the wallet engine’s `wallet.wallet2` diagnostic stream through an anonymous pipe. It recognizes [Monero’s block request and response lines](https://github.com/monero-project/monero/blob/v0.18.5.5/src/wallet/wallet2.cpp#L3200-L3232). A zero marks the start of a request. A positive, bounded decimal reports the node height on a response. The guardian discards the requested start height. The UI records local uptime when each marker arrives. The stream can contain sensitive information in memory. Plover discards all other text, sends stderr and the log file to `/dev/null` and makes no additional network requests for the ETA. If the format changes the estimate may be unavailable. Neither sync completion nor spending authorization depends on this display.
* Copying an address or displaying its QR code leaves labels and usage unchanged. Label edits appear immediately and save in the background. A lock or quit can interrupt an unfinished save. The same address may appear again until a payment arrives. Choose a different subaddress for each payer. A partial scan can miss earlier payments. Labels remain in the local wallet and cannot be recovered from the seed.
* **Keychain.** By default, Plover generates a random 256-bit password for each new or restored wallet. Before making the wallet available, it saves the password in this Mac’s login Keychain with synchronization disabled and the default application access policy. Plover uses a hash of the wallet path for lookup. A guessable wallet name can still be inferred. Plover never saves recovery words, offsets, private keys or RPC passwords in Keychain.
* **Access.** Plover requests Mac authentication before retrieving a password. This check runs in the app. A person with sufficient Keychain access may recover the password. You can choose a nonempty password at setup or use **Set password** after Mac authentication. Plover offers no option to forget the sole generated password. Previously saved custom passwords remain optional and can be removed in Settings.
* **Recovery.** Set a custom password before moving or renaming wallet files. If you have already moved them, return them to the original location and filename. If the generated password is lost, restore under a different name using the original recovery phrase with any seed offset, or the original keys. Local labels and notes may be lost. Backups can retain previous passwords.
* **Payments.** Anyone using an unlocked full wallet can review and confirm payments without authenticating again. Plover requires Mac authentication to display a recovery phrase or private key, then hides the secret automatically.
* **Contacts.** The wallet interface no longer reads or edits the address book. Existing entries can remain in the wallet files.

## Locking and local limits

**Unlocked wallet.** The default inactivity setting is **Never**. Spending access remains available until you lock or close the wallet. Minimizing the window leaves the session unlocked. Choose a timer in **Settings → Privacy** to lock after inactivity. Anyone at an unlocked Mac may see balances, transaction history and wallet details.

**Locking and closing.** Press **⌘L**, lock macOS, switch users, sleep the display or let the chosen timer expire to lock the wallet. Locking closes the wallet, invalidates reviewed transactions and stops both the wallet engine and Tor. The guardian allows a short graceful exit before forcing termination. Interrupting a transaction can leave its delivery uncertain. Check history before retrying. Plover does not automatically resend a payment.

**Power and sleep.** By default, [Plover asks macOS to prevent idle system sleep](Sources/Plover/ScanActivity.swift) during foreground online catch-up. The display can sleep. This costs battery power, and the request can appear in system diagnostics. Plover releases it on close, when caught up to the node’s reported height, or after ten minutes without a local height increase. It can request it again as scanning progresses. An inaccurate node report can affect this timing. Closing the lid or explicitly [putting the Mac to sleep](https://support.apple.com/guide/mac-help/put-your-mac-to-sleep-or-wake-it-mh10330/mac) can interrupt scanning. To let macOS idle normally, turn off **Prevent idle sleep while catching up** in **Settings → Privacy**.

Setup, backup and credential screens still time out.

## Other local limits

* Swift strings, framework buffers, swap and crash records cannot be guaranteed to erase immediately. Anyone who controls the unlocked Mac, a malicious input method, another same-user process, accessibility tools, screen recording or backups may see sensitive information. Mac authentication for protected secrets cannot protect against a compromised OS.
* Copy buttons request a current-Mac-only clipboard and mark content as concealed. Plover clears its unchanged clipboard entry after 60 seconds or on lock. Clipboard managers can still retain content. CSV activity exports are unencrypted. Keep wallet-related files off shared or synchronized storage. Local-volume checks cannot detect every third-party sync tool.
* The app does not check for updates. Review Monero and Tor security releases and rebuild with verified revisions when necessary. Apple signing and notarization do not assess the wallet’s financial correctness or privacy.

## Reporting a concern

Contact the maintainer privately through the same channel used to obtain the alpha. Do not post personal data, wallet material or reports about an unresolved security issue in a public issue tracker. Use a fresh disposable wallet to reproduce ordinary bugs.

## Before distribution

Review the source, signing certificates, payment display, key recovery and subprocess boundaries independently. Test on each supported macOS version, including offline failure and interrupted submission paths. Supply corresponding source and notices for distributed components as their licenses require. Do not advertise anonymous or faster operation on the strength of a local smoke test.
