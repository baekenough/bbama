#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="bbama"
APP_BUNDLE="$ROOT_DIR/dist/${APP_NAME}.app"
ICON_SRC="$ROOT_DIR/assets/icon-source.jpg"
VERSION="$(tr -d '[:space:]' < "$ROOT_DIR/VERSION")"

echo "[1/4] Building Rust bbama-core (release)..."
MACOSX_DEPLOYMENT_TARGET=14.0 cargo build --release --manifest-path "$ROOT_DIR/core/Cargo.toml"

echo "[2/4] Building Swift executable (release)..."
cd "$ROOT_DIR"
swift build -c release

BIN_DIR="$(swift build -c release --show-bin-path)"
BIN_PATH="${BIN_DIR}/${APP_NAME}"
if [ ! -x "$BIN_PATH" ] && [ -x "$ROOT_DIR/.build/out/Products/Release/${APP_NAME}" ]; then
    BIN_PATH="$ROOT_DIR/.build/out/Products/Release/${APP_NAME}"
fi

echo "[3/4] Packaging ${APP_BUNDLE} + AppIcon.icns..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources/workers"

cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/${APP_NAME}"
cp -R "$ROOT_DIR/workers/kordoc" "$APP_BUNDLE/Contents/Resources/workers/kordoc"

# Prune non-macOS binaries and dev-only files (.d.ts, sourcemaps, docs) from bundled node_modules
KORDOC_NM="$APP_BUNDLE/Contents/Resources/workers/kordoc/node_modules"
rm -rf "$KORDOC_NM/onnxruntime-node/bin/napi-v6/win32" \
       "$KORDOC_NM/onnxruntime-node/bin/napi-v6/linux" \
       "$KORDOC_NM/@img/sharp-wasm32"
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
</dict>
</plist>
PLIST

chmod +x "$APP_BUNDLE/Contents/MacOS/${APP_NAME}"

echo "[4/4] Applying ad-hoc code signature..."
codesign --force --deep --sign - "$APP_BUNDLE" 2>/dev/null || true

echo "✅ Done! App bundle ready: $APP_BUNDLE"
