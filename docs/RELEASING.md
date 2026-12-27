# Stage a macOS alpha

Only run [macOS alpha](../.github/workflows/release.yml) from reviewed code on `main` in the private `EkuboProtocol/plover` repository. The release job requires the `macos-release` environment. Its deployment branch policy must allow only the branch `main`, with no tag rules. Review every workflow change before merging. Anyone able to change code on that branch can potentially use the signing credentials. Restrict repository write access accordingly.

Store the following values in that environment only. Never commit passwords, private keys, archives or API key material.

| Secret | Purpose |
| --- | --- |
| `MACOS_CERTIFICATE_P12_BASE64` | Base64 of an encrypted Developer ID Application PKCS#12 archive |
| `MACOS_CERTIFICATE_PASSWORD` | Archive password |
| `APPLE_TEAM_ID` | Expected Apple signing team |
| `APPLE_API_KEY_P8_BASE64` | Base64 of the dedicated App Store Connect API key |
| `APPLE_API_KEY_ID` | Key identifier |
| `APPLE_API_ISSUER_ID` | Team key issuer identifier |

The team API key has Developer permissions across the organization. Rotate or revoke it through App Store Connect if its use changes. Revisit the environment and signing policy before changing repository visibility. A public repository will not pass the current workflow guards.

1. Set the version and increment the build in `Resources/Info.plist`. Update the About text, website, README and [verification guide](VERIFY.md), including the certificate fingerprint if the signer changed. Run the local verification checks and review the commit.
2. In Actions, choose **macOS alpha**, select **main**, enter the version without a leading v and keep **dry_run** enabled to test without credentials. To stage a signed build, repeat with **dry_run** disabled. A signed run always repeats the tests. Keep the branch unchanged through completion.
3. Review the resulting **draft prerelease**. GitHub creates the release tag on publication. The draft links directly to its commit. Verify both assets and the exact commit before distributing anything. Follow [Verify Plover](VERIFY.md) on another Mac. A draft is visible to repository writers only.
4. If Apple rejects a submission, use the notarization history and log to diagnose it before trying again. If release creation stops partway through, inspect the draft and its assets. The workflow refuses to overwrite an existing tag or release.
5. Publication and Pages deployment require separate approval. See [Pages setup](PAGES.md).
