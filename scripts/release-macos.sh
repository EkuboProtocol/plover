#!/bin/bash
# Internal stages of the manual release workflow. No signing credentials
# belong in the checkout, the dry run or the step that creates the draft.
set +x
set -euo pipefail
fail() { echo "$*" >&2; exit 1; }

# Keep Apple inputs out of child process environments, including build tools.
p12=${MACOS_CERTIFICATE_P12_BASE64:-}
password=${MACOS_CERTIFICATE_PASSWORD:-}
team=${APPLE_TEAM_ID:-}
key=${APPLE_API_KEY_P8_BASE64:-}
key_id=${APPLE_API_KEY_ID:-}
issuer=${APPLE_API_ISSUER_ID:-}
unset MACOS_CERTIFICATE_P12_BASE64 MACOS_CERTIFICATE_PASSWORD APPLE_TEAM_ID
unset APPLE_API_KEY_P8_BASE64 APPLE_API_KEY_ID APPLE_API_ISSUER_ID

repo=moodysalem/plover
[[ "${GITHUB_ACTIONS:-}" == true && "${GITHUB_EVENT_NAME:-}" == workflow_dispatch &&
   "${GITHUB_REPOSITORY:-}" == "$repo" && "${GITHUB_REF:-}" == refs/heads/main &&
   "${RUNNER_ENVIRONMENT:-}" == github-hosted && "${RUNNER_OS:-}" == macOS &&
   "${RUNNER_ARCH:-}" == ARM64 && "${RUNNER_TEMP:-}" == /* ]] ||
    fail "Run the macOS alpha workflow on the private repository's main branch."
cd "${GITHUB_WORKSPACE:?}"
stage="$RUNNER_TEMP/plover-release-${GITHUB_RUN_ID:?}-${GITHUB_RUN_ATTEMPT:?}"
keychain="$stage/signing.keychain-db"
mountpoint="$stage/volume"
runner_keychains=()
cleanup() {
    [[ -d "$stage" && ! -L "$stage" ]] || return 0
    local failed=0
    if [[ -d "$mountpoint" && "$(stat -f %d "$mountpoint")" != "$(stat -f %d "$stage")" ]]; then
        hdiutil detach "$mountpoint" -quiet || hdiutil detach "$mountpoint" -force -quiet || failed=1
    fi
    if [[ -e "$keychain" ]]; then
        security delete-keychain "$keychain" || failed=1
    fi
    if (( ${#runner_keychains[@]} )); then
        # The signed tests use disposable items in the hosted runner's login
        # keychain. Deleting the isolated signing keychain leaves an empty list.
        security list-keychains -d user -s "${runner_keychains[@]}" || failed=1
    fi
    find -x "$stage" -depth -delete || failed=1
    return "$failed"
}
if [[ "${1:-}" == cleanup ]]; then cleanup; exit 0; fi

version=${RELEASE_VERSION:?}
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ &&
   "$version" == "$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)" ]] ||
    fail "Use the exact version from Resources/Info.plist."
[[ "$GITHUB_SHA" =~ ^[0-9a-f]{40}$ && "$(git rev-parse HEAD)" == "$GITHUB_SHA" ]] ||
    fail "The checkout does not match the workflow commit."
tag="v$version"
app="dist/Plover-$version.app"
filename="Plover-$version-arm64.dmg"
image="dist/$filename"

preflight() {
    # List releases with write access to include drafts. An API error must
    # never be mistaken for an available version.
    gh api "repos/$repo" | jq -e --arg repo "$repo" \
        '.full_name == $repo and .private == true and .default_branch == "main"' >/dev/null ||
        fail "A private moodysalem/plover repository with main as default is required."
    [[ "$(gh api "repos/$repo/git/ref/heads/main" --jq .object.sha)" == "$GITHUB_SHA" ]] ||
        fail "The main branch has moved. Start a new run."
    gh api --paginate "repos/$repo/git/matching-refs/tags/$tag" |
        jq -se --arg ref "refs/tags/$tag" 'length > 0 and all(.[][]; .ref != $ref)' >/dev/null ||
        fail "Cannot confirm that tag $tag is unused."
    gh api --paginate "repos/$repo/releases?per_page=100" |
        jq -se --arg tag "$tag" 'length > 0 and all(.[][]; .tag_name != $tag)' >/dev/null ||
        fail "Cannot confirm that release $tag is unused."
}

sign_release() {
    [[ -n "$p12" && -n "$password" && "$team" =~ ^[A-Z0-9]{10}$ ]] ||
        fail "Missing Developer ID certificate, password or team ID."
    printf '%s' "$p12" | /usr/bin/base64 -D > "$stage/certificate.p12"
    unset p12
    local pass identity requirement entry
    while IFS= read -r entry; do
        [[ "$entry" == /* ]] || fail "Unexpected runner keychain path."
        runner_keychains+=("$entry")
    done < <(security list-keychains -d user | sed -E 's/^[[:space:]]*"//; s/"$//')
    (( ${#runner_keychains[@]} )) || fail "Runner keychain list unavailable."
    pass=$(/usr/bin/openssl rand -hex 32)
    echo "::add-mask::$pass"
    security create-keychain -p "$pass" "$keychain"
    security set-keychain-settings -lut 1200 "$keychain"
    security unlock-keychain -p "$pass" "$keychain"
    security import "$stage/certificate.p12" -f pkcs12 -x -k "$keychain" \
        -P "$password" -T /usr/bin/codesign >/dev/null
    unset password
    unlink "$stage/certificate.p12"
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$pass" "$keychain" >/dev/null
    unset pass
    # This disposable VM only needs the isolated signing keychain.
    security list-keychains -d user -s "$keychain"
    identity=$(security find-identity -v -p codesigning "$keychain" |
        awk '/"Developer ID Application:/ {print $2}')
    [[ "$identity" =~ ^[A-Fa-f0-9]{40}$ ]] || fail "Expected exactly one valid Developer ID Application identity."
    SIGN_TIMESTAMP=1 SIGN_IDENTITY="$identity" scripts/build.sh --versioned
    requirement="anchor apple generic and certificate leaf[subject.OU] = \"$team\""
    codesign --verify --strict --deep -R="$requirement" "$app"
    SIGN_IDENTITY="$identity" scripts/dmg.sh "$app" --timestamp
    for file in "$app" "$app"/Contents/Resources/runtime/bin/* "$image"; do
        codesign --verify --strict -R="$requirement" "$file"
        codesign -dv --verbose=4 "$file" 2>&1 | grep '^Timestamp=' >/dev/null ||
            fail "Missing secure timestamp on $file."
    done
}

notarize() {
    [[ -n "$key" && "$key_id" =~ ^[A-Za-z0-9]+$ ]] || fail "Missing App Store Connect key or key ID."
    local args=(--key "$stage/AuthKey.p8" --key-id "$key_id")
    if [[ -n "$issuer" ]]; then
        args+=(--issuer "$issuer")
    else
        xcrun notarytool submit --help | grep -i 'Individual API Keys' >/dev/null ||
            fail "Use a Team API key and APPLE_API_ISSUER_ID with this notarytool."
    fi
    printf '%s' "$key" | /usr/bin/base64 -D > "$stage/AuthKey.p8"
    unset key
    xcrun notarytool submit "$image" "${args[@]}" --wait --timeout 35m --output-format json > "$stage/result.json"
    unlink "$stage/AuthKey.p8"
    jq -e '.status == "Accepted"' "$stage/result.json" >/dev/null ||
        fail "Apple did not accept the image. Check the notarization history."
    xcrun stapler staple "$image"
    xcrun stapler validate "$image"
    hdiutil verify "$image"
    codesign --verify --strict "$image"
    spctl --assess --type open --context context:primary-signature --verbose=4 "$image"
    mkdir "$mountpoint"
    hdiutil attach -readonly -nobrowse -noautoopen -quiet -mountpoint "$mountpoint" "$image"
    codesign --verify --deep --strict "$mountpoint/Plover.app"
    spctl --assess --type execute --verbose=4 "$mountpoint/Plover.app"
    hdiutil detach -quiet "$mountpoint"
    # Stapling changes the DMG. Only this final digest goes to GitHub.
    (cd dist && shasum -a 256 "$filename" > SHA256SUMS && shasum -a 256 -c SHA256SUMS)
}

draft() {
    local digest sums
    digest=$(shasum -a 256 "$image" | awk '{print $1}')
    sums=$(shasum -a 256 dist/SHA256SUMS | awk '{print $1}')
    [[ "$(cat dist/SHA256SUMS)" == "$digest  $filename" ]] || fail "Wrong release checksum."
    preflight
    gh release create "$tag" "$image" dist/SHA256SUMS --repo "$repo" --target "$GITHUB_SHA" \
        --draft --prerelease --title "Plover $version alpha" --notes-file - <<EOF
For disposable Stagenet wallets only. Never enter a real seed or send funds.

Apple silicon, macOS 14 or later. Developer ID signed and notarized.
[Source](https://github.com/$repo/tree/$GITHUB_SHA) · [Verification](https://github.com/$repo/blob/$GITHUB_SHA/docs/VERIFY.md)

    $digest  $filename
EOF
    gh api --paginate "repos/$repo/releases?per_page=100" |
        jq -se --arg tag "$tag" --arg sha "$GITHUB_SHA" --arg name "$filename" \
            --arg digest "sha256:$digest" --arg sums "sha256:$sums" '
            [.[][] | select(.tag_name == $tag)] | length == 1 and
            (.[0] | .draft and .prerelease and .target_commitish == $sha and
              (.assets | length == 2 and all(.[]; .state == "uploaded") and
                any(.[]; .name == $name and .digest == $digest) and
                any(.[]; .name == "SHA256SUMS" and .digest == $sums)))' >/dev/null ||
        fail "Check the draft, commit and uploaded digests before proceeding."
}

case "${1:-}" in
    check)
        brew install sequoia-sq
        SIGN_IDENTITY=- SIGN_TIMESTAMP=0 scripts/build.sh --versioned
        scripts/prepare-monero.sh --test-daemon
        swift run WalletChecks --regtest
        python3 Tests/GuardianChecks.py
        python3 Tests/NodeInfoChecks.py
        scripts/check-keychain.sh
        PLOVER_TEST_BUNDLE="$PWD/$app" scripts/check-interface.sh --locked-catch-up --all
        ;;
    preflight) preflight ;;
    prepare)
        brew install sequoia-sq
        scripts/prepare-runtime.sh
        swift build -c release --product Plover
        ;;
    sign|notarize)
        mkdir -m 700 "$stage"
        trap cleanup EXIT
        trap 'exit 1' INT HUP TERM
        if [[ "$1" == sign ]]; then sign_release; else notarize; fi
        ;;
    draft) draft ;;
    *) fail "Unknown workflow stage." ;;
esac
