# Plover on GitHub Pages

The static site lives in [docs](./). Its HTML uses two local SVGs and a stylesheet. It has no JavaScript, forms, cookies set by Plover or third-party assets. GitHub will receive normal web requests from visitors once the site is published. The wallet never loads the site.

## Preview

From the project root, run `python3 -m http.server 8000 --bind 127.0.0.1 --directory docs` and open [the local site](http://127.0.0.1:8000/). Check the narrow and wide layouts, risk warning, version, system requirements, privacy model, source tag and download links. The download link is for a published prerelease. It will remain unavailable to visitors while the release is a draft.

## Publish after approval

Keep Pages disabled while the project is private. Review the entire history and the contents of this directory before public distribution. Every file in this folder will be served, including the disposable screenshots and project notes. Resolve the [launch checklist](VERIFY.md) and publish the intended tag and prerelease first.

After the repository is public, choose **Settings → Pages → Deploy from a branch**, select **main** and **/docs**, and save. See [GitHub’s publishing source guide](https://docs.github.com/en/pages/getting-started-with-github-pages/configuring-a-publishing-source-for-your-github-pages-site). No custom workflow, deployment secret or build tool is needed. Verify [the published site](https://moodysalem.github.io/plover/) and all its links in a signed-out browser. Future changes to `docs/` on `main` update the site.
