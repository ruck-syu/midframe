#!/bin/bash
# Publish from the Mac that holds the Developer ID identity and notary profile.
set -euo pipefail
cd "$(dirname "$0")/.."

version="$(cat VERSION)"
component='(0|[1-9][0-9]*)'
if [[ ! "$version" =~ ^$component\.$component\.$component$ || -n "${TEST_BUILD:-}" ]]; then
    echo "Release builds require a stable major.minor.patch VERSION and no TEST_BUILD." >&2
    exit 1
fi

repo="${MIDFRAME_RELEASE_REPO:-ruck-syu/midframe}"
if [[ ! "$repo" =~ ^[a-zA-Z0-9-]+/[a-zA-Z0-9_-][a-zA-Z0-9._-]*$ ]]; then
    echo "MIDFRAME_RELEASE_REPO must be owner/repository." >&2
    exit 1
fi

app=build/Midframe.app
zip="build/Midframe-$version.zip"
manifest=build/latest.json
prepare_manifest() {
    local plist="$app/Contents/Info.plist"
    test -s "$zip"
    test "$(plutil -extract CFBundleShortVersionString raw "$plist")" = "$version"
    test "$(plutil -extract MidframeReleaseRepository raw "$plist")" = "$repo"
    codesign --verify --strict --deep "$app"
    local bytes digest
    bytes="$(stat -f %z "$zip")"
    test "$bytes" -le 268435456
    digest="$(shasum -a 256 "$zip" | cut -d ' ' -f1)"
    jq -n --arg version "$version" --rawfile notes "$1" --argjson size "$bytes" --arg sha256 "$digest" \
        '{version: $version, notes: $notes, size: $size, sha256: $sha256}' > "$manifest"
    test "$(stat -f %z "$manifest")" -le 2097152
}

# Offline packaging check for CI. Never publishes.
if [[ "${1:-}" == --check-package ]]; then
    prepare_manifest VERSION
    exit 0
fi
if [[ $# != 1 || ! -s "$1" || "${SIGN_IDENTITY:-}" != "Developer ID Application: "* || -z "${NOTARY_PROFILE:-}" ]]; then
    echo "Set SIGN_IDENTITY and NOTARY_PROFILE, then run ./scripts/release.sh path/to/notes.md" >&2
    exit 1
fi
if [[ "$(gh repo view "$repo" --json visibility -q .visibility)" != PUBLIC ]]; then
    echo "Updates need public assets. Set MIDFRAME_RELEASE_REPO to a public distribution repository." >&2
    exit 1
fi

# Fail fast, before the slow build and notarization.
if [[ -n "$(git status --porcelain)" ]]; then
    echo "The working tree has uncommitted changes. Commit or stash them before releasing." >&2
    exit 1
fi
if gh api "repos/$repo/git/ref/tags/v$version" >/dev/null 2>&1 \
    || gh release view "v$version" --repo "$repo" >/dev/null 2>&1; then
    echo "v$version already exists on $repo. Bump VERSION first." >&2
    exit 1
fi
published_json="$(mktemp)"
trap 'rm -f "$published_json"' EXIT
status="$(curl -sSL -o "$published_json" -w '%{http_code}' "https://github.com/$repo/releases/latest/download/latest.json")" || {
    echo "Couldn't fetch the published manifest from $repo." >&2
    exit 1
}
if [[ "$status" == 200 ]]; then
    published="$(jq -r .version "$published_json")"
    if [[ ! "$published" =~ ^$component\.$component\.$component$ ]]; then
        echo "The published manifest has an invalid version: $published" >&2
        exit 1
    fi
    IFS=. read -r new_major new_minor new_patch <<< "$version"
    IFS=. read -r old_major old_minor old_patch <<< "$published"
    if ! (( new_major > old_major || (new_major == old_major && (new_minor > old_minor
            || (new_minor == old_minor && new_patch > old_patch))) )); then
        echo "VERSION $version must be greater than the published $published." >&2
        exit 1
    fi
elif [[ "$status" != 404 ]]; then
    echo "GitHub returned HTTP $status for the published manifest." >&2
    exit 1
fi

MIDFRAME_RELEASE_REPO="$repo" ./scripts/build-app.sh
prepare_manifest "$1"
xcrun stapler validate "$app"
args=(--repo "$repo" --latest --title "Midframe $version" --notes-file "$1")
if [[ "$repo" == ruck-syu/midframe ]]; then
    args+=(--target "$(git rev-parse HEAD)")
fi
gh release create "v$version" "$zip" "$manifest" "${args[@]}"
