# Tor Expert Bundle

Plover stages only `tor` and `libevent-2.1.7.dylib` from the Tor Project's
[macOS arm64 Expert Bundle 16.0.4](https://archive.torproject.org/tor-package-archive/torbrowser/16.0.4/).
Tor is a separate executable. Its version output identifies the binary as
GPLv3. This directory contains the GPLv3 text and the Tor, libevent and
OpenSSL notices shipped with that bundle.

* [Tor 0.4.9.18 source](https://archive.torproject.org/tor-package-archive/tor-0.4.9.18.tar.gz)
* [Tor Browser build scripts and dependency sources](https://gitlab.torproject.org/tpo/applications/tor-browser-build/-/tree/tbb-16.0.4-build2/projects)
* [Tor Browser Developers signing certificate instructions](https://support.torproject.org/tor-browser/getting-started/verifying-tor-browser/)

The public certificate in `scripts/tor` is the ASCII-armored form of the
[project's WKD record](https://openpgpkey.torproject.org/.well-known/openpgpkey/torproject.org/hu/kounek7zrdx745qydx6p59t9mqjpuhdf).
Its fingerprint is `EF6E286DDA85EA2A4BA7DE684E2C6E8793298290`.
The detached signature is upstream's signature on the compressed archive.
Run `scripts/prepare-tor.sh` to verify the SHA-256 digest and OpenPGP
signature before extraction. Packaging replaces the Mac code signature.
