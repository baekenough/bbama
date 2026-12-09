#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
echo "[bbama] Building Rust bbama-core (release staticlib)..."
MACOSX_DEPLOYMENT_TARGET=14.0 cargo build --release --manifest-path "$ROOT_DIR/core/Cargo.toml"
echo "[bbama] Built: $ROOT_DIR/core/target/release/libbbama_core.a"
