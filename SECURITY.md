# Plover privacy and security

This is an unaudited wallet. The checks in this repository demonstrate specific behaviors with disposable keys. They do not establish anonymity, the absence of information leaks, or the safety of using real funds. Never include recovery words, wallet files, passwords, keys, private transaction data or signed transaction files in a bug report.

## Connections

| Choice | Wallet engine network policy |
| --- | --- |
| Offline | A loopback RPC listener with no outbound network rule. Used for every creation and recovery. |
| Tor | One outbound port on loopback, assigned to a private bundled Tor process. The engine uses SOCKS to reach a single v3 onion service for sync and broadcast. |
| Local node | One explicit loopback port for an independently managed Monero daemon. Plover cannot enforce that daemon's peer or proxy settings. |

The app gives the engine a numeric loopback bind address, an untrusted daemon setting and disabled DNS. An extra macOS sandbox profile limits the engine's network access. Launch fails if that profile cannot be applied. This depends on macOS continuing to provide `sandbox-exec`. The app itself is not an App Sandbox app. The Tor process must contact the Tor network. It uses its own state directory, retains entry guards across sessions and accepts only onion destinations. A Tor failure never switches to direct remote traffic. The app monitors process liveness and locks on detected process exit.

This policy differs from [Feather's default Tor policy](https://docs.featherwallet.org/guides/tor-support) during initial sync. A remote node can still correlate requests, timing, scan ranges, transaction submissions and proof queries. It can withhold data, give misleading fee estimates or report an incorrect tip. Plover uses upstream Monero's built-in wallet checks. It does not implement every additional [Feather remote-node mitigation](https://docs.featherwallet.org/guides/nodes). A successful scan describes the selected node's view. Tor use itself may be visible to the network operator.

## Local data and lock behavior

* Wallets reside under `~/Library/Application Support/Plover.noindex/<network>/Wallets/`. Monero handles password encryption and wallet storage. Wallet names, file sizes, timestamps, Tor state and the existence of wallets are observable on the Mac. The per-wallet view-only flag lives inside the encrypted cache. An absent flag is treated as view-only.
* The app stages enrollment in a unique private directory. It publishes only the closed cache and keys. A failed key import cannot replace an existing file. The system may retain traces of generated files in backups, snapshots or crash diagnostics.
* The RPC client uses the system libcurl with proxies and redirects disabled. Each process gets a new Digest password through an anonymous pipe. The app creates a short-lived TLS key and certificate using the system OpenSSL command, verifies the certificate and its pinned public key, then removes the temporary files after startup. Wallet secrets stay out of command-line arguments. The app discards wallet stdout and stderr. The guardian disables wallet core dumps and terminates the engine when the parent pipe closes.
* Locking cancels operations and invalidates the RPC session. The guardian allows a short graceful exit before forcing termination. A lock can interrupt a long scan or an in-flight transaction. Successful review does not guarantee delivery. Check history before retrying. Plover does not automatically resend an ambiguous payment.
* Swift strings, framework buffers, swap and crash records cannot be guaranteed to erase immediately. Anyone who controls the unlocked Mac, a malicious input method, another same-user process, accessibility tools, screen recording or backups may see sensitive information. Mac authentication is a local confirmation gate. It cannot protect against a compromised OS.
* Copy buttons request a current-Mac-only clipboard and mark content as concealed. Plover clears its unchanged clipboard entry after 60 seconds or on lock. Clipboard managers can still retain content. CSV activity exports are unencrypted. Keep wallet-related files off shared or synchronized storage. Local-volume checks cannot detect every third-party sync tool.
* The app does not check for updates. Review Monero and Tor security releases and rebuild with verified revisions when necessary. An Apple Development signature does not amount to notarization or an external audit.

## Before distribution

Review the source, signing certificates, payment display, key recovery and subprocess boundaries independently. Test on each supported macOS version, including offline failure and interrupted submission paths. Supply corresponding source and notices for distributed components as their licenses require. Do not advertise anonymous or faster operation on the strength of a local smoke test.
