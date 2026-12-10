#!/usr/bin/env bash
# Fetch the official Bun runtime for macOS arm64, verify it, and print the
# absolute path of the verified `bun` binary on stdout (logs go to stderr).
#
# Verification on every run:
#   1. sha256 of the release zip must match the entry in the release's SHASUMS256.txt
#   2. the extracted binary must pass `codesign --verify --strict` and be signed by
#      Oven's Developer ID team (TeamIdentifier=7FRXF46ZSN)
set -euo pipefail

# workers/kordoc/bun.lock is "lockfileVersion": 2, which Bun 1.3.x cannot parse
# ("Unknown lockfile version"), so the pin must be a 1.4.x release.
BUN_VERSION="${BUN_VERSION:-1.4.5}"
BUN_ASSET="bun-darwin-aarch64.zip"
BUN_TEAM_ID="7FRXF46ZSN"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CACHE_DIR="$ROOT_DIR/build/cache/bun/$BUN_VERSION"
BASE_URL="https://github.com/oven-sh/bun/releases/download/bun-v${BUN_VERSION}"
ZIP_PATH="$CACHE_DIR/$BUN_ASSET"
SUMS_PATH="$CACHE_DIR/SHASUMS256.txt"
EXTRACT_DIR="$CACHE_DIR/extracted"
BUN_BIN="$EXTRACT_DIR/${BUN_ASSET%.zip}/bun"

log() { echo "[fetch-bun] $*" >&2; }
die() { echo "[fetch-bun] ERROR: $*" >&2; exit 1; }

download() {
    local url="$1" dest="$2"
    log "Downloading $url"
    curl -fsSL --retry 3 -o "$dest.partial" "$url"
    mv -f "$dest.partial" "$dest"
}

mkdir -p "$CACHE_DIR"

if [ -f "$SUMS_PATH" ] && [ -f "$ZIP_PATH" ]; then
    log "Using cached Bun v$BUN_VERSION from $CACHE_DIR"
else
    [ -f "$SUMS_PATH" ] || download "$BASE_URL/SHASUMS256.txt" "$SUMS_PATH"
    [ -f "$ZIP_PATH" ] || download "$BASE_URL/$BUN_ASSET" "$ZIP_PATH"
fi

# 1. Checksum (every run, cached or not).
EXPECTED_SHA="$(awk -v f="$BUN_ASSET" '$2 == f || $2 == "*" f { print $1 }' "$SUMS_PATH")"
case "$EXPECTED_SHA" in
    "") die "no entry for $BUN_ASSET in $SUMS_PATH" ;;
    *[!0-9a-fA-F]*) die "unexpected SHASUMS256.txt entry for $BUN_ASSET: $EXPECTED_SHA" ;;
esac
ACTUAL_SHA="$(shasum -a 256 "$ZIP_PATH" | awk '{ print $1 }')"
if [ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]; then
    die "sha256 mismatch for $ZIP_PATH (expected $EXPECTED_SHA, got $ACTUAL_SHA). Remove $CACHE_DIR and retry."
fi
log "sha256 OK: $BUN_ASSET $ACTUAL_SHA"

# Re-extract from the verified zip every run so the binary always matches the checksum.
rm -rf "$EXTRACT_DIR"
mkdir -p "$EXTRACT_DIR"
unzip -q "$ZIP_PATH" -d "$EXTRACT_DIR"
[ -f "$BUN_BIN" ] || die "bun binary not found at $BUN_BIN after unzip"
chmod +x "$BUN_BIN"

# 2. Code signature: must be intact and issued to Oven's Developer ID team.
codesign --verify --strict "$BUN_BIN" >&2 || die "codesign --verify --strict failed for $BUN_BIN"
TEAM_ID="$(codesign -dv "$BUN_BIN" 2>&1 | awk -F= '$1 == "TeamIdentifier" { print $2 }')"
if [ "$TEAM_ID" != "$BUN_TEAM_ID" ]; then
    die "unexpected TeamIdentifier '${TEAM_ID:-<none>}' for $BUN_BIN (expected $BUN_TEAM_ID)"
fi
log "codesign OK: TeamIdentifier=$TEAM_ID"

ACTUAL_VERSION="$("$BUN_BIN" --version)"
if [ "$ACTUAL_VERSION" != "$BUN_VERSION" ]; then
    die "bun --version reports '$ACTUAL_VERSION' (expected $BUN_VERSION)"
fi
log "bun --version: $ACTUAL_VERSION"

printf '%s\n' "$BUN_BIN"
