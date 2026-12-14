#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="bbama"
APP_BUNDLE="$ROOT_DIR/dist/${APP_NAME}.app"
ICON_SRC="$ROOT_DIR/assets/icon-source.jpg"
VERSION="$(tr -d '[:space:]' < "$ROOT_DIR/VERSION")"
# "-" (default) = ad-hoc signature. Set BBAMA_SIGN_IDENTITY to a "Developer ID Application"
# identity (name or SHA-1) for a hardened-runtime, timestamped build that can be notarized.
SIGN_ID="${BBAMA_SIGN_IDENTITY:--}"
# Team that signs the official Bun release binaries (also enforced by fetch-bun.sh).
BUN_TEAM_ID="7FRXF46ZSN"

# Fails if any path inside $1 contains a byte outside printable ASCII.
# Why: a Finder drag-copy rewrites non-ASCII names from NFC to NFD, so they no longer
# match the names sealed in the code signature ("a sealed resource is missing or invalid")
# and the installed app fails signature verification.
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

echo "[1/6] Fetching Bun runtime & kordoc worker dependencies..."
BUN_BIN="$("$ROOT_DIR/scripts/fetch-bun.sh")"
[ -x "$BUN_BIN" ] || { echo "ERROR: fetch-bun.sh did not return an executable bun path" >&2; exit 1; }
if [ ! -d "$ROOT_DIR/workers/kordoc/node_modules" ]; then
    (cd "$ROOT_DIR/workers/kordoc" && "$BUN_BIN" install --frozen-lockfile)
fi

echo "[2/6] Building Rust bbama-core (release)..."
MACOSX_DEPLOYMENT_TARGET=14.0 cargo build --release --manifest-path "$ROOT_DIR/core/Cargo.toml"

echo "[3/6] Building Swift executable (release)..."
cd "$ROOT_DIR"
swift build -c release

BIN_DIR="$(swift build -c release --show-bin-path)"
BIN_PATH="${BIN_DIR}/${APP_NAME}"
if [ ! -x "$BIN_PATH" ] && [ -x "$ROOT_DIR/.build/out/Products/Release/${APP_NAME}" ]; then
    BIN_PATH="$ROOT_DIR/.build/out/Products/Release/${APP_NAME}"
fi

echo "[4/6] Packaging ${APP_BUNDLE} + AppIcon.icns..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources/workers"

cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/${APP_NAME}"
cp "$ROOT_DIR/docs/UNICODE-LICENSE.txt" "$APP_BUNDLE/Contents/Resources/"
# Bundled Bun runtime: copied byte-for-byte so Oven's Developer ID signature stays intact.
# It is never re-signed below.
cp "$BUN_BIN" "$APP_BUNDLE/Contents/MacOS/bun"
chmod 755 "$APP_BUNDLE/Contents/MacOS/bun"
cp -R "$ROOT_DIR/workers/kordoc" "$APP_BUNDLE/Contents/Resources/workers/kordoc"

# Prune non-macOS binaries and dev-only files (.d.ts, sourcemaps, docs) from bundled node_modules.
# kordoc/templates is pruned too: it only serves kordoc's form-fill feature (resolveBuiltinTemplate),
# which the worker never calls (it only uses kordoc.parse), and its file names are Hangul (non-ASCII),
# which breaks the signature seal after a Finder copy (see assert_ascii_paths).
KORDOC_NM="$APP_BUNDLE/Contents/Resources/workers/kordoc/node_modules"
rm -rf "$KORDOC_NM/onnxruntime-node/bin/napi-v6/win32" \
       "$KORDOC_NM/onnxruntime-node/bin/napi-v6/linux" \
       "$KORDOC_NM/@img/sharp-wasm32" \
       "$KORDOC_NM/kordoc/templates"
find "$KORDOC_NM" -type f \( \
    -name "*.d.ts" -o -name "*.d.mts" -o -name "*.d.cts" \
    -o -name "*.map" -o -name "*.tsbuildinfo" \
    -o -name "README*" -o -name "CHANGELOG*" -o -name "HISTORY*" \
\) -delete
find "$KORDOC_NM" -type d \( -name "test" -o -name "tests" -o -name "__tests__" -o -name "docs" -o -name "examples" \) -prune -exec rm -rf {} +

ICONSET_DIR="/tmp/bbama-AppIcon.iconset"
rm -rf "$ICONSET_DIR"
if [ -f "$ICON_SRC" ]; then
    swift "$ROOT_DIR/scripts/generate-icon.swift" "$ICONSET_DIR" "$ICON_SRC"
else
    swift "$ROOT_DIR/scripts/generate-icon.swift" "$ICONSET_DIR"
fi

python3 -c '
import struct, sys
src, dst = sys.argv[1], sys.argv[2]
chunks = []
for tag, fn in [(b"ic07","icon_128x128.png"),(b"ic08","icon_256x256.png"),(b"ic09","icon_512x512.png"),(b"ic10","icon_512x512@2x.png")]:
    data = open(f"{src}/{fn}", "rb").read()
    chunks.append(tag + struct.pack(">I", len(data) + 8) + data)
body = b"".join(chunks)
with open(dst, "wb") as f:
    f.write(b"icns" + struct.pack(">I", len(body) + 8) + body)
' "$ICONSET_DIR" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET_DIR"

cat > "$APP_BUNDLE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>ko</string>
    <key>CFBundleExecutable</key>
    <string>bbama</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.sangyi.bbama</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>bbama</string>
    <key>CFBundleDisplayName</key>
    <string>bbama</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${VERSION}</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAppleEventsUsageDescription</key>
    <string>런처의 시스템 명령(로그아웃·재시작·시스템 종료·휴지통 비우기·다크 모드 전환)을 실행하려면 loginwindow, Finder, System Events에 명령을 보내야 합니다.</string>
</dict>
</plist>
PLIST

chmod +x "$APP_BUNDLE/Contents/MacOS/${APP_NAME}"

echo "[5/6] Checking bundle paths are ASCII-only..."
assert_ascii_paths "$APP_BUNDLE" || exit 1

# Sign inside-out without --deep: --deep would re-sign the bundled bun and drop
# Oven's signature, entitlements (JIT) and hardened runtime settings.
if [ "$SIGN_ID" = "-" ]; then
    echo "[6/6] Applying ad-hoc code signature & verifying..."
    codesign --force --sign - --entitlements "$ROOT_DIR/scripts/bbama.entitlements" "$APP_BUNDLE"
else
    echo "[6/6] Signing with '$SIGN_ID' (hardened runtime + timestamp) & verifying..."
    # Nested Mach-O code (native node modules, dylibs) under Contents/Resources first.
    # Contents/MacOS/bun is intentionally left untouched.
    SIGNED_COUNT=0
    while IFS= read -r -d '' macho_candidate; do
        case "$(file -b "$macho_candidate")" in
            *Mach-O*)
                echo "    signing ${macho_candidate#"$APP_BUNDLE/"}"
                codesign --force --sign "$SIGN_ID" --options runtime --timestamp "$macho_candidate"
                SIGNED_COUNT=$((SIGNED_COUNT + 1))
                ;;
        esac
    done < <(find "$APP_BUNDLE/Contents/Resources" -type f -print0)
    echo "    signed ${SIGNED_COUNT} nested Mach-O file(s)"
    codesign --force --sign "$SIGN_ID" --options runtime --timestamp --entitlements "$ROOT_DIR/scripts/bbama.entitlements" "$APP_BUNDLE"
fi

codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"
codesign --verify --strict "$APP_BUNDLE/Contents/MacOS/bun"
BUNDLED_BUN_TEAM="$(codesign -dv "$APP_BUNDLE/Contents/MacOS/bun" 2>&1 | awk -F= '$1 == "TeamIdentifier" { print $2 }')"
if [ "$BUNDLED_BUN_TEAM" != "$BUN_TEAM_ID" ]; then
    echo "ERROR: bundled bun TeamIdentifier is '${BUNDLED_BUN_TEAM:-<none>}' (expected $BUN_TEAM_ID); its signature was altered." >&2
    exit 1
fi
echo "    bundled bun signature intact (TeamIdentifier=$BUNDLED_BUN_TEAM)"

echo "✅ Done! App bundle ready: $APP_BUNDLE"
