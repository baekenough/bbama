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
# Optional release signing, shared with build-app.sh. Unset or "-" = ad-hoc build, DMG unsigned.
SIGN_ID="${BBAMA_SIGN_IDENTITY:--}"
# Optional notarization: keychain profile created with `xcrun notarytool store-credentials`.
# When set, both the app bundle and the DMG are notarized and stapled (an app dragged out of
# the DMG must carry its own ticket to pass Gatekeeper offline).
NOTARY_PROFILE="${BBAMA_NOTARY_PROFILE:-}"

# Submits $1 to the Apple notary service and exits 1 unless the status is Accepted.
# $2 is a human-readable label for log messages.
notarize_or_die() {
    local file="$1" label="$2" notary_rc=0 notary_out notary_status notary_id
    echo "    Submitting ${label} to the Apple notary service (keychain profile '$NOTARY_PROFILE'); this can take minutes..."
    notary_out="$(xcrun notarytool submit "$file" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json)" || notary_rc=$?
    notary_status="$(printf '%s' "$notary_out" | plutil -extract status raw -o - - 2>/dev/null || true)"
    notary_id="$(printf '%s' "$notary_out" | plutil -extract id raw -o - - 2>/dev/null || true)"
    if [ "$notary_status" != "Accepted" ]; then
        echo "ERROR: notarization of ${label} was not accepted (status '${notary_status:-unknown}', notarytool exit ${notary_rc})." >&2
        [ -z "$notary_out" ] || printf '%s\n' "$notary_out" >&2
        if [ -n "$notary_id" ]; then
            echo "       Details: xcrun notarytool log $notary_id --keychain-profile \"$NOTARY_PROFILE\"" >&2
        fi
        exit 1
    fi
    echo "    Notarization of ${label} accepted (submission $notary_id)."
}

# Fails if any path inside $1 contains a byte outside printable ASCII.
# Why: a Finder drag-copy rewrites non-ASCII names from NFC to NFD, so they no longer
# match the names sealed in the code signature and the installed app fails verification.
assert_ascii_paths() {
    local dir="$1" listing offending rc=0
    listing="$(cd "$dir" && find . -print)" || { echo "ERROR: could not list $dir" >&2; return 1; }
    offending="$(printf '%s\n' "$listing" | LC_ALL=C grep -a '[^ -~]')" || rc=$?
    case "$rc" in
        0)
            echo "ERROR: non-ASCII paths inside $dir (Finder copies would rewrite them to NFD and break the signature seal):" >&2
            printf '%s\n' "$offending" | sed 's/^/  /' >&2
            return 1
            ;;
        1) return 0 ;;
        *) echo "ERROR: path check failed for $dir (grep exit $rc)" >&2; return 1 ;;
    esac
}

if [ -n "$NOTARY_PROFILE" ] && [ "$SIGN_ID" = "-" ]; then
    echo "ERROR: BBAMA_NOTARY_PROFILE is set but BBAMA_SIGN_IDENTITY is not." >&2
    echo "       Notarization requires a Developer ID Application identity: set BBAMA_SIGN_IDENTITY too." >&2
    exit 1
fi

# Rebuild when the bundle is missing, was built for another VERSION (stale bundle),
# or is not Developer ID signed while a release identity is requested.
REBUILD_REASON=""
if [ ! -d "$APP_BUNDLE" ]; then
    REBUILD_REASON="App bundle not found"
else
    BUNDLE_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_BUNDLE/Contents/Info.plist" 2>/dev/null || true)"
    if [ "$BUNDLE_VERSION" != "$VERSION" ]; then
        REBUILD_REASON="App bundle is stale (bundle version '${BUNDLE_VERSION:-unknown}', VERSION '${VERSION}')"
    elif [ "$SIGN_ID" != "-" ]; then
        case "$(codesign -dvv "$APP_BUNDLE" 2>&1 || true)" in
            *"Authority=Developer ID Application"*) ;;
            *) REBUILD_REASON="App bundle is not Developer ID signed but BBAMA_SIGN_IDENTITY is set" ;;
        esac
    fi
fi
if [ -n "$REBUILD_REASON" ]; then
    echo "${REBUILD_REASON}. Running build-app.sh first..."
    "$ROOT_DIR/scripts/build-app.sh"
fi

if [ -n "$NOTARY_PROFILE" ]; then
    echo "[0/6] Notarizing & stapling the app bundle (release only)..."
    if xcrun stapler validate -q "$APP_BUNDLE"; then
        echo "    App bundle already has a stapled ticket; skipping submission."
    else
        # A dedicated EXIT trap covers failures (notarize_or_die exits 1, staple may fail).
        # It is cleared right after the explicit cleanup, before the later verify-mount trap is installed.
        APP_ZIP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/bbama-notarize.XXXXXX")"
        trap 'rm -rf "$APP_ZIP_DIR"' EXIT
        ditto -c -k --keepParent "$APP_BUNDLE" "$APP_ZIP_DIR/bbama.zip"
        notarize_or_die "$APP_ZIP_DIR/bbama.zip" "the app bundle"
        echo "    Stapling the app bundle..."
        xcrun stapler staple "$APP_BUNDLE"
        rm -rf "$APP_ZIP_DIR"
        trap - EXIT
    fi
    xcrun stapler validate "$APP_BUNDLE"
    # Confirm that stapling did not break the code signature seal.
    codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"
fi

echo "[1/6] Preparing DMG staging folder..."
rm -rf "$STAGE_DIR" "$RW_DMG" "$DMG_OUT"
mkdir -p "$STAGE_DIR/.background"

cp -R "$APP_BUNDLE" "$STAGE_DIR/${APP_NAME}.app"
ln -s /Applications "$STAGE_DIR/Applications"

swift "$ROOT_DIR/scripts/generate-dmg-bg.swift" "$STAGE_DIR/.background/background.png"

echo "[2/6] Creating writable DMG..."
hdiutil create \
    -volname "$VOL_NAME" \
    -srcfolder "$STAGE_DIR" \
    -ov \
    -format UDRW \
    "$RW_DMG" >/dev/null

echo "[3/6] Applying Finder window layout & background..."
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

echo "[4/6] Compressing final UDZO DMG..."
hdiutil convert "$RW_DMG" \
    -format UDZO \
    -imagekey zlib-level=9 \
    -o "$DMG_OUT" >/dev/null

rm -rf "$STAGE_DIR" "$RW_DMG"

if [ "$SIGN_ID" != "-" ]; then
    echo "[5/6] Signing DMG with '$SIGN_ID'..."
    codesign --force --sign "$SIGN_ID" --timestamp "$DMG_OUT"
    codesign --verify --strict --verbose=2 "$DMG_OUT"

    if [ -n "$NOTARY_PROFILE" ]; then
        notarize_or_die "$DMG_OUT" "the DMG"
        echo "    Stapling the DMG..."
        xcrun stapler staple "$DMG_OUT"
        spctl -a -t open --context context:primary-signature -v "$DMG_OUT"
    fi
else
    echo "[5/6] Skipping DMG signing & notarization (ad-hoc build; set BBAMA_SIGN_IDENTITY / BBAMA_NOTARY_PROFILE for a release)."
fi

echo "[6/6] Verifying the app inside the DMG..."
VERIFY_MNT="$(mktemp -d "${TMPDIR:-/tmp}/bbama-dmg-verify.XXXXXX")"
VERIFY_ATTACHED=0
cleanup_verify_mount() {
    if [ "$VERIFY_ATTACHED" = 1 ]; then
        hdiutil detach "$VERIFY_MNT" -quiet || hdiutil detach "$VERIFY_MNT" -force || true
        VERIFY_ATTACHED=0
    fi
    # Last command must succeed so the trap never changes the script's exit status.
    rmdir "$VERIFY_MNT" 2>/dev/null || true
}
trap cleanup_verify_mount EXIT

hdiutil attach "$DMG_OUT" -readonly -nobrowse -noautoopen -mountpoint "$VERIFY_MNT" >/dev/null
VERIFY_ATTACHED=1
codesign --verify --deep --strict --verbose=2 "$VERIFY_MNT/${APP_NAME}.app"
assert_ascii_paths "$VERIFY_MNT/${APP_NAME}.app" || exit 1
if [ -n "$NOTARY_PROFILE" ]; then
    xcrun stapler validate "$VERIFY_MNT/${APP_NAME}.app"
    spctl -a -t exec -vv "$VERIFY_MNT/${APP_NAME}.app"
    if command -v syspolicy_check >/dev/null 2>&1; then
        syspolicy_check distribution "$VERIFY_MNT/${APP_NAME}.app"
    fi
fi
hdiutil detach "$VERIFY_MNT" -quiet
VERIFY_ATTACHED=0

echo "✅ Installer created: $DMG_OUT"
ls -lh "$DMG_OUT"
