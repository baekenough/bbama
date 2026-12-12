#!/bin/bash
# Run the Swift regressions with macOS Command Line Tools (no XCTest dependency).
set -euo pipefail
cd "$(dirname "$0")/.."
bash scripts/build-core.sh
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
sources=()
while IFS= read -r -d '' path; do
    sources+=("$path")
done < <(find Sources/bbama -name '*.swift' ! -name 'BbamaApp.swift' -print0)
swiftc -parse-as-library -swift-version 6 -I Sources/CBbamaCore -L core/target/release \
    -lbbama_core -framework Carbon -framework QuickLookUI -framework ServiceManagement \
    "${sources[@]}" scripts/LauncherTests.swift -o "$dir/tests"
"$dir/tests"
