#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="bbama"
VERSION="$(tr -d '[:space:]' < "$ROOT_DIR/VERSION")"
APP_BUNDLE="$ROOT_DIR/dist/${APP_NAME}.app"
DMG_NAME="${APP_NAME}-${VERSION}-arm64.dmg"
DMG_OUT="$ROOT_DIR/dist/${DMG_NAME}"
STAGE_DIR="/tmp/bbama-dmg-stage"
RW_DMG="/tmp/bbama-rw.dmg"
VOL_NAME="${APP_NAME} ${VERSION}"

if [ ! -d "$APP_BUNDLE" ]; then
    echo "App bundle not found. Running build-app.sh first..."
    "$ROOT_DIR/scripts/build-app.sh"
fi

echo "[1/4] Preparing DMG staging folder..."
rm -rf "$STAGE_DIR" "$RW_DMG" "$DMG_OUT"
mkdir -p "$STAGE_DIR/.background"

cp -R "$APP_BUNDLE" "$STAGE_DIR/${APP_NAME}.app"
ln -s /Applications "$STAGE_DIR/Applications"

swift "$ROOT_DIR/scripts/generate-dmg-bg.swift" "$STAGE_DIR/.background/background.png"

echo "[2/4] Creating writable DMG..."
hdiutil create \
    -volname "$VOL_NAME" \
    -srcfolder "$STAGE_DIR" \
    -ov \
    -format UDRW \
    "$RW_DMG" >/dev/null

echo "[3/4] Applying Finder window layout & background..."
MOUNT_DIR="/Volumes/${VOL_NAME}"
hdiutil detach "$MOUNT_DIR" -force >/dev/null 2>&1 || true
hdiutil attach -readwrite -noverify -noautoopen "$RW_DMG" >/dev/null

osascript <<OSA || true
tell application "Finder"
    tell disk "${VOL_NAME}"
        open
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set the bounds of container window to {240, 180, 840, 560}
        set viewOptions to the icon view options of container window
        set arrangement of viewOptions to not arranged
        set icon size of viewOptions to 112
        set background picture of viewOptions to file ".background:background.png"
        set position of item "${APP_NAME}.app" of container window to {165, 195}
        set position of item "Applications" of container window to {435, 195}
        update without registering applications
        delay 1
        close
    end tell
end tell
OSA

sync
hdiutil detach "$MOUNT_DIR" -quiet || hdiutil detach "$MOUNT_DIR" -force

echo "[4/4] Compressing final UDZO DMG..."
hdiutil convert "$RW_DMG" \
    -format UDZO \
    -imagekey zlib-level=9 \
    -o "$DMG_OUT" >/dev/null

rm -rf "$STAGE_DIR" "$RW_DMG"
echo "✅ Installer created: $DMG_OUT"
ls -lh "$DMG_OUT"
