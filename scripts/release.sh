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

tmp_paths=()
cleanup() {
    if [[ ${#tmp_paths[@]} -gt 0 ]]; then
        rm -rf "${tmp_paths[@]}"
    fi
}
trap cleanup EXIT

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

    # Validate the built ZIP itself: extract and check bundle metadata, signature, entry count and total size.
    local extract_dir extracted_app extracted_plist entry_count extracted_bytes
    extract_dir="$(mktemp -d)"
    tmp_paths+=("$extract_dir")
    /usr/bin/tar -xf "$zip" -C "$extract_dir" Midframe.app
    extracted_app="$extract_dir/Midframe.app"
    extracted_plist="$extracted_app/Contents/Info.plist"
    test "$(plutil -extract CFBundleIdentifier raw "$extracted_plist")" = "dev.midframe.Midframe"
    test -n "$(plutil -extract CFBundleVersion raw "$extracted_plist")"
    test "$(plutil -extract CFBundleShortVersionString raw "$extracted_plist")" = "$version"
    codesign --verify --deep --strict "$extracted_app"
    entry_count="$(find "$extract_dir" -mindepth 1 | wc -l | tr -d ' ')"
    test "$entry_count" -le 20000
    extracted_bytes="$(find "$extract_dir" -type f -exec stat -f %z {} + | awk '{sum += $1} END {print sum + 0}')"
    test "$extracted_bytes" -le 1073741824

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
tmp_paths+=("$published_json")
status="$(curl -sSL --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 60 -o "$published_json" -w '%{http_code}' "https://github.com/$repo/releases/latest/download/latest.json")" || {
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

notes_file="$(mktemp)"
tmp_paths+=("$notes_file")
short_sha="$(git rev-parse --short HEAD)"
cat "$1" > "$notes_file"
printf '\n\n(source: %s)\n' "$short_sha" >> "$notes_file"

args=(--repo "$repo" --draft --title "Midframe $version" --notes-file "$notes_file")
if [[ "$repo" == ruck-syu/midframe ]]; then
    args+=(--target "$(git rev-parse HEAD)")
fi
gh release create "v$version" "$zip" "$manifest" "${args[@]}"

assets="$(gh release view "v$version" --repo "$repo" --json assets --jq '.assets | map(.name)')"
echo "$assets" | jq -e --arg z "Midframe-$version.zip" 'index($z) != null and index("latest.json") != null' >/dev/null || {
    echo "Draft release v$version is missing expected assets; leaving it unpublished." >&2
    exit 1
}
gh release edit "v$version" --repo "$repo" --draft=false --latest
