#!/bin/bash
# Packages a signed build/Midframe.app into a styled drag-to-Applications DMG.
# Usage: ./scripts/make-dmg.sh [output.dmg]
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="$(cat VERSION)"
APP="build/Midframe.app"
OUT="${1:-build/Midframe-$VERSION.dmg}"
VOL_NAME="Midframe"
BG_DIR_NAME=".background"

test -d "$APP" || { echo "error: $APP not found. Run ./scripts/build-app.sh first." >&2; exit 1; }
codesign --verify --deep --strict "$APP"

TMP="$(mktemp -d)"
STAGE="$TMP/stage"
RW_DMG="$TMP/rw.dmg"
MOUNT="/Volumes/$VOL_NAME"
# If a previous volume with the same name is mounted, use a unique mount point.
if [[ -d "$MOUNT" ]]; then
    MOUNT="$TMP/mount"
fi

DEV=""
cleanup() {
    if [[ -n "$DEV" ]]; then
        hdiutil detach "$DEV" -quiet 2>/dev/null || hdiutil detach "$DEV" -force -quiet 2>/dev/null || true
    elif mount | grep -q " on $MOUNT "; then
        hdiutil detach "$MOUNT" -quiet 2>/dev/null || hdiutil detach "$MOUNT" -force -quiet 2>/dev/null || true
    fi
    rm -rf "$TMP"
}
trap cleanup EXIT

echo "==> Generating Retina DMG background"
swift scripts/make-dmg-bg.swift "$TMP/bg.png" "$TMP/bg@2x.png" "$VERSION"
tiffutil -cathidpicheck "$TMP/bg.png" "$TMP/bg@2x.png" -out "$TMP/background.tiff" >/dev/null

echo "==> Staging $VOL_NAME"
mkdir -p "$STAGE/$BG_DIR_NAME"
ditto "$APP" "$STAGE/Midframe.app"
ln -s /Applications "$STAGE/Applications"
cp "$TMP/background.tiff" "$STAGE/$BG_DIR_NAME/background.tiff"
if [[ -f build/AppIcon.icns ]]; then
    cp build/AppIcon.icns "$STAGE/.VolumeIcon.icns"
fi

# Size writable image generously (~40 MB headroom) for HFS+ metadata and .DS_Store.
APP_KB="$(du -sk "$STAGE" | awk '{print $1}')"
DMG_KB=$((APP_KB + 40960))

echo "==> Creating writable image"
hdiutil create -srcfolder "$STAGE" -volname "$VOL_NAME" -fs HFS+ \
    -fsargs "-c c=64,a=16,e=16" -format UDRW -size "${DMG_KB}k" "$RW_DMG" >/dev/null

echo "==> Mounting image to apply Finder layout"
mkdir -p "$MOUNT"
DEV="$(hdiutil attach -readwrite -noverify -noautoopen -mountpoint "$MOUNT" "$RW_DMG" | awk 'NR==1{print $1}')"
if [[ -f "$MOUNT/.VolumeIcon.icns" ]] && command -v SetFile >/dev/null 2>&1; then
    SetFile -a C "$MOUNT"
    SetFile -a V "$MOUNT/.VolumeIcon.icns"
fi

echo "==> Styling Finder window"
osascript - "$MOUNT" "$MOUNT/$BG_DIR_NAME/background.tiff" <<'APPLESCRIPT'
on run argv
    set mountPath to item 1 of argv
    set bgPath to item 2 of argv
    set volFolder to POSIX file mountPath as alias
    set bgAlias to POSIX file bgPath as alias
    tell application "Finder"
        set f to folder volFolder
        open f
        set win to container window of f
        set current view of win to icon view
        set toolbar visible of win to false
        set statusbar visible of win to false
        set pathbar visible of win to false
        set sidebar width of win to 0
        -- 660x420 content area + title bar height
        set the bounds of win to {240, 180, 900, 628}
        set viewOptions to the icon view options of win
        set arrangement of viewOptions to not arranged
        set icon size of viewOptions to 128
        set text size of viewOptions to 13
        set label position of viewOptions to bottom
        set background picture of viewOptions to bgAlias
        set position of item "Midframe.app" of f to {176, 204}
        set position of item "Applications" of f to {484, 204}
        close container window of f
        open f
        update f without registering applications
        delay 2
        close container window of f
    end tell
end run
APPLESCRIPT

sync
chmod -Rf go-w "$MOUNT" >/dev/null 2>&1 || true
echo "==> Detaching writable image"
hdiutil detach "$DEV" -quiet || hdiutil detach "$MOUNT" -quiet
DEV=""

echo "==> Compressing to $OUT"
rm -f "$OUT"
hdiutil convert "$RW_DMG" -format UDZO -imagekey zlib-level=9 -o "$OUT" >/dev/null
hdiutil verify "$OUT" >/dev/null

# Verify the app signature inside the finished compressed DMG.
VERIFY_MNT="$TMP/verify"
mkdir -p "$VERIFY_MNT"
hdiutil attach "$OUT" -mountpoint "$VERIFY_MNT" -readonly -nobrowse -quiet
codesign --verify --deep --strict "$VERIFY_MNT/Midframe.app"
hdiutil detach "$VERIFY_MNT" -quiet

echo "==> Done: $OUT ($(stat -f %z "$OUT") bytes)"
