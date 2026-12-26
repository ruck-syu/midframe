#!/bin/bash
# Builds, packages and signs build/Midframe.app.
#
# Signing (first match wins):
#   SIGN_IDENTITY=...           see below
#   local identity              if scripts/setup-local-signing.sh has been run: a self-signed
#                               identity that stays stable across rebuilds, so macOS keeps the
#                               Screen Recording permission (this Mac only)
#   otherwise                   ad-hoc signature (macOS asks for permission again after every
#                               rebuild; avoid)
#   SIGN_IDENTITY="Developer ID Application: Name (TEAMID)"
#                               real signature with hardened runtime + secure timestamp
#   NOTARY_PROFILE=<profile>    also notarize and staple (needs SIGN_IDENTITY; create the profile
#                               once with `xcrun notarytool store-credentials <profile>`)
#
# TEST_BUILD=1                  unversioned test build: no version in Info.plist, and the outputs
#                               are build/Midframe.zip and build/Midframe.dmg
#
# Output: build/Midframe.app and build/Midframe-<version>.zip
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="$(cat VERSION)"
BUILD="$(date -u +%Y%m%d%H%M)"
APP="build/Midframe.app"
IDENTITY="${SIGN_IDENTITY:--}"
LOCAL_KEYCHAIN="$HOME/Library/Keychains/midframe-signing.keychain-db"
LOCAL_NAME="Midframe Local Signing"
KEYCHAIN_ARGS=()
if [[ -z "${SIGN_IDENTITY:-}" && -f "$LOCAL_KEYCHAIN" ]]; then
    security unlock-keychain -p midframe-local "$LOCAL_KEYCHAIN"
    IDENTITY="$(security find-identity -p codesigning "$LOCAL_KEYCHAIN" | awk -v n="\"$LOCAL_NAME\"" '$0 ~ n {print $2; exit}')"
    if [[ -z "$IDENTITY" ]]; then
        echo "error: local keychain exists at $LOCAL_KEYCHAIN but contains no \"$LOCAL_NAME\" codesigning identity. Run scripts/setup-local-signing.sh or set SIGN_IDENTITY." >&2
        exit 1
    fi
    KEYCHAIN_ARGS=(--keychain "$LOCAL_KEYCHAIN")
fi

echo "==> Building release binary"
SDK_VER="$(xcrun --show-sdk-version)"
swift build -c release --arch arm64 \
    -Xlinker -platform_version -Xlinker macos -Xlinker 14.0 -Xlinker "$SDK_VER"
BIN="$(swift build -c release --arch arm64 --show-bin-path)/Midframe"
if [[ "${SDK_VER%%.*}" -ge 26 ]]; then
    if ! BIN_SDK="$(vtool -show-build "$BIN" | awk '$1 == "sdk" {print $2}')" ||
        [[ "${BIN_SDK%%.*}" -lt 26 ]]; then
        echo "error: Midframe has SDK stamp ${BIN_SDK:-missing} with macOS SDK $SDK_VER. Liquid Glass requires a stamp of 26.0 or newer." >&2
        exit 1
    fi
fi

echo "==> Rendering icon"
mkdir -p build
if [[ ! -f build/AppIcon.icns || scripts/make-icon.swift -nt build/AppIcon.icns ]]; then
    ICONSET="build/AppIcon.iconset"
    rm -rf "$ICONSET"; mkdir -p "$ICONSET"
    swift scripts/make-icon.swift build/icon-1024.png
    for s in 16 32 128 256 512; do
        sips -z $s $s build/icon-1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
        sips -z $((s * 2)) $((s * 2)) build/icon-1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
    done
    iconutil -c icns "$ICONSET" -o build/AppIcon.icns
    rm -rf "$ICONSET"
fi

echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Midframe"
cp build/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
echo "==> Compiling the motion models (Models/*.mlpackage)"
shopt -s nullglob
for m in Models/*.mlpackage; do
    xcrun coremlcompiler compile "$m" "$APP/Contents/Resources/" >/dev/null
done
shopt -u nullglob
cp Packaging/Info.plist "$APP/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$APP/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$BUILD" "$APP/Contents/Info.plist"
if [[ -n "${MIDFRAME_RELEASE_REPO:-}" ]]; then
    plutil -insert MidframeReleaseRepository -string "$MIDFRAME_RELEASE_REPO" "$APP/Contents/Info.plist"
elif [[ "${TEST_BUILD:-}" != "1" ]]; then
    echo "warning: building versioned app without MIDFRAME_RELEASE_REPO; automatic updates will be disabled." >&2
fi
if [[ -n "${TEST_BUILD:-}" ]]; then
    /usr/libexec/PlistBuddy -c "Delete :CFBundleShortVersionString" -c "Delete :CFBundleVersion" "$APP/Contents/Info.plist"
fi
plutil -lint "$APP/Contents/Info.plist" >/dev/null

if [[ "$IDENTITY" == "-" ]]; then
    echo "==> Signing (ad-hoc — run scripts/setup-local-signing.sh to keep permissions across rebuilds)"
    codesign --force --options runtime --sign - "$APP"
elif [[ ${#KEYCHAIN_ARGS[@]} -gt 0 ]]; then
    echo "==> Signing ($LOCAL_NAME)"
    codesign --force --options runtime "${KEYCHAIN_ARGS[@]}" --sign "$IDENTITY" "$APP"
else
    echo "==> Signing ($IDENTITY)"
    codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP"
fi
codesign --verify --deep --strict --verbose=2 "$APP"

if [[ -n "${TEST_BUILD:-}" ]]; then ZIP="build/Midframe.zip"; else ZIP="build/Midframe-$VERSION.zip"; fi
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"

if [[ -n "${NOTARY_PROFILE:-}" ]]; then
    if [[ "${SIGN_IDENTITY:-}" != "Developer ID Application: "* ]]; then
        echo "error: notarization needs SIGN_IDENTITY starting with \"Developer ID Application: \"" >&2
        exit 1
    fi
    echo "==> Notarizing"
    xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$APP"
    xcrun stapler validate "$APP"
    rm -f "$ZIP"
    ditto -c -k --keepParent "$APP" "$ZIP"
    spctl --assess --type execute --verbose "$APP"
fi

if [[ -n "${TEST_BUILD:-}" ]]; then
    echo "==> Packaging build/Midframe.dmg"
    STAGE="$(mktemp -d)"
    trap 'rm -rf "$STAGE"' EXIT
    ditto "$APP" "$STAGE/Midframe.app"
    ln -s /Applications "$STAGE/Applications"
    hdiutil create -volname Midframe -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov build/Midframe.dmg >/dev/null
    rm -rf "$STAGE"
    trap - EXIT
    echo "==> Done: $APP (unversioned test build)"
    echo "    $ZIP"
    echo "    build/Midframe.dmg"
else
    echo "==> Done: $APP ($VERSION, build $BUILD)"
    echo "    $ZIP"
fi
