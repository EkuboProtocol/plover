# Plover on GitHub Pages

The static site in [docs](./) is staged for **v0.1.8**. Keep the repository private and Pages disabled until publication is approved. The page uses two local SVGs and a stylesheet. It has no JavaScript, forms, cookies set by Plover or third-party assets. GitHub will receive normal web requests from visitors once the site is published. The wallet never loads the site.

## Preview

From the project root, run `python3 -m http.server 8000 --bind 127.0.0.1 --directory docs` and open [the local site](http://127.0.0.1:8000/). Check the narrow and wide layouts, Stagenet warning, version, system requirements, [Tor node selection](VERIFY.md#check-tor-node-selection), [lock behavior](VERIFY.md#test-the-lock-behavior) and [unlocked payment access](VERIFY.md#check-one-unlock-access). The download, source and verification links target the release tag. Visitors cannot use them while the repository is private or the release is a draft.

## Publish after approval

Review the entire history and the contents of this directory before public distribution. Every file in this folder will be served, including screenshots of disposable wallets, project notes and the [0.1.1 archive](VERIFY-0.1.1.md). Complete the [launch checklist](VERIFY.md#before-public-distribution) and verify the final DMG’s Developer ID signature, stapled notarization ticket and post-stapling checksum. The [release workflow](../.github/workflows/release.yml) stages a private draft only. Publish the intended tag and prerelease before enabling Pages.

After the repository is public, choose **Settings → Pages → Deploy from a branch**, select **main** and **/docs**, and save. See [GitHub’s publishing source guide](https://docs.github.com/en/pages/getting-started-with-github-pages/configuring-a-publishing-source-for-your-github-pages-site). No custom workflow, deployment secret or build tool is needed. Verify [the published site](https://moodysalem.github.io/plover/) and all its links in a signed-out browser. Future changes to `docs/` on `main` update the site.
