# bbama

A lightweight, native macOS menu-bar launcher that replaces Spotlight for everyday tasks (app launching, calculator, instant file search) and can find documents from vague natural-language descriptions using the AI CLI you already have installed (`claude` or `codex`). It indexes Korean office formats (HWP/HWPX, PDF, DOCX, XLSX, PPTX) and uses no vector embeddings.

> The UI and design documents are written in Korean.

## Features

- **Global hotkey launcher**: a floating panel opened with `⌥Space` (default) or `⌘Space` (selectable in Settings; disable Spotlight's own `⌘Space` shortcut first).
- **App launcher** with fuzzy matching, including Korean initial-consonant (choseong) matching.
- **Quick calculator** for arithmetic expressions.
- **Instant local document search** over file names, folder paths, outlines, and body text, using SQLite FTS5 (trigram tokenizer).
- **Document indexing** of the home directory with filesystem watching (FSEvents), BLAKE3 change detection, and exclusion rules for system, cloud, hidden, and build folders.
  - `md`, `txt`, `csv` are parsed natively by the Rust core.
  - `hwp`, `hwpx`, `pdf`, `docx`, `xlsx`, `pptx`, `rtf` are parsed on demand by a [kordoc](https://www.npmjs.com/package/kordoc) worker run with Bun.
- **AI natural-language search** (`Tab` in the launcher; `⇧Tab` bypasses the cache): ranks candidates through the `claude` or `codex` CLI, with a local result cache.
- **AI memory cards**: batch-generated one-line summaries, tags, and entities per document, stored in a lightweight SQLite-based graph.
- **Quick Look** preview (`⌘Y`), **reveal in Finder** (`⌘Enter`), **copy path** (`⌘C`).
- **Settings window** with four tabs (General, AI engine, Indexing, Status/cache) and launch-at-login via `SMAppService`.
- **Updater**: manual, checksum-verified in-app updates from GitHub releases (Settings → Update); no automatic checks.

## Architecture

```
bbama.app (single native process)
├── Swift 6 UI: menu bar, launcher NSPanel, settings, hotkey (Carbon), FSEvents, Quick Look
├── Rust core (libbbama_core.a, statically linked, C ABI with JSON payloads)
│     scanner + BLAKE3, markdown/txt/csv parser, Korean fuzzy matcher,
│     calculator, SQLite (FTS5 + graph), search/catalog
└── On-demand child processes (started when needed, then exit)
      ├── bun workers/kordoc/kordoc-worker.mjs   (binary document parsing)
      └── claude / codex CLI                     (natural-language search, memory cards)
```

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the FFI surface, SQLite schema, and AI adapter details, and [docs/PRD.md](docs/PRD.md) for the product spec (both in Korean).

## Requirements

- macOS 14 or later (`Package.swift` platform `.macOS(.v14)`; the build scripts set `MACOSX_DEPLOYMENT_TARGET=14.0`). The DMG script names its output `arm64`, so Apple Silicon is the intended target.
- Swift toolchain supporting `swift-tools-version: 6.0` (Xcode with Swift 6).
- Rust toolchain with `cargo` (the crate uses edition 2024).
- [Bun](https://bun.sh) for the kordoc worker.
- Python 3 (used by `build-app.sh` to write the `.icns` file) and `codesign` (ad-hoc signing).
- Optional, for AI features: the `claude` (Claude Code) and/or `codex` CLI, already logged in. Default lookup paths are `/opt/homebrew/bin/{claude,codex,bun}`; paths can be changed in Settings.

## Install

1. Download `bbama-<version>-arm64.dmg` from the [latest release](https://github.com/baekenough/bbama/releases/latest) (Apple Silicon, macOS 14+).
2. Open the DMG and drag `bbama.app` into Applications.
3. The app is ad-hoc signed and not notarized, so Gatekeeper blocks the first launch. Use either option:
   - Right-click (Control-click) `bbama.app` in Applications, choose **Open**, then **Open** again.
   - Or remove the quarantine flag: `xattr -dr com.apple.quarantine /Applications/bbama.app`
   - On recent macOS the right-click route may not offer **Open**. In that case, try launching the app once, then go to System Settings → Privacy & Security and click **Open Anyway**.
4. Install [Bun](https://bun.sh) (`brew install oven-sh/bun/bun` or `curl -fsSL https://bun.sh/install | bash`). It is required for indexing HWP/PDF/Office documents. If the configured path does not exist, the app searches `/opt/homebrew/bin`, `/usr/local/bin`, `~/.bun/bin`, `~/.local/bin`, and `/usr/bin`, in that order. You can change the path in Settings.
5. Optional, for AI search: install the `claude` or `codex` CLI and log in.
6. Optional: grant Full Disk Access (System Settings → Privacy & Security → Full Disk Access) if you want the home folder fully indexed.

## Updating

bbama has a manual in-app updater. It never checks for updates automatically and shows no notifications; it only runs when you ask it to.

1. Open Settings → **업데이트** (Update) and click **업데이트 확인** (Check for updates).
2. If a newer GitHub release exists, its release notes are shown and you can choose to install it.
3. bbama downloads the release DMG, verifies it against the SHA-256 digest of the release asset, then quits, replaces the app, and relaunches.

In-place installation requires bbama to be in a writable location such as `/Applications`; otherwise the updater reports that it cannot install.

The updater first shipped in 0.1.1. If you are on 0.1.0, which has no updater, install 0.1.1 manually once (see [Install](#install)); later updates can then be done in-app.

## Build from source

```bash
# Install the worker dependency (kordoc) - build-app.sh copies workers/kordoc
# including node_modules into the app bundle
( cd workers/kordoc && bun install )

# Build the Rust core only (core/target/release/libbbama_core.a)
./scripts/build-core.sh

# Build the full app bundle -> dist/bbama.app
./scripts/build-app.sh

# Build a DMG installer -> dist/bbama-<version>-arm64.dmg
# (the version is read from the root VERSION file by both build scripts)
./scripts/build-dmg.sh

# Launch
open dist/bbama.app
```

`build-app.sh` runs `cargo build --release`, `swift build -c release`, packages the bundle (with `LSUIElement`, so there is no Dock icon), and applies an ad-hoc code signature. `build-dmg.sh` calls `build-app.sh` first if `dist/bbama.app` does not exist.

## Usage

1. Launch the app (see [Install](#install) for the first-launch steps); it lives in the menu bar.
2. Press `⌥Space` (or your chosen hotkey) to open the launcher and start typing.
3. Keys in the launcher:

| Key | Action |
| --- | --- |
| `Enter` | Open the file / launch the app |
| `⌘Enter` | Reveal in Finder |
| `⌘Y` | Quick Look preview |
| `⌘C` | Copy path |
| `Tab` | Run AI natural-language search |
| `⇧Tab` | Run AI search, bypassing the cache |

4. For AI features, pick `claude` or `codex` in Settings and make sure the CLI is installed and logged in.

## Data location

Settings (`settings.json`) and the index database (`index.db`) are stored under `~/Library/Application Support/bbama/`.

## Project layout

```
bbama/
├── Sources/
│   ├── CBbamaCore/     # modulemap for the Rust C header
│   └── bbama/          # Swift app: App, Bridge, Launcher, Indexing, Search, AI
├── core/               # Rust crate bbama-core (staticlib): db, scanner, parser, search
├── workers/kordoc/     # Bun worker that parses HWP/PDF/Office documents
├── scripts/            # build-core.sh, build-app.sh, build-dmg.sh, icon/DMG helpers
├── docs/               # PRD.md, ARCHITECTURE.md
├── assets/             # app icon source
└── Package.swift
```

## License

Released under the [MIT License](LICENSE).
