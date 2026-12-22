# bbama

**English** | [한국어](README.ko.md)

A lightweight, native macOS menu-bar launcher that replaces Spotlight for everyday tasks (app launching, calculator, instant file search) and can find documents from vague natural-language descriptions using the AI CLI you already have installed (`claude` or `codex`). It indexes Korean office formats (HWP/HWPX, PDF, DOCX, XLSX, PPTX) and uses no vector embeddings.

> The UI and design documents are written in Korean.

## Features

- **Global hotkey launcher**: a floating panel opened with `⌥Space` (default) or `⌘Space` (selectable in Settings; disable Spotlight's own `⌘Space` shortcut first).
- **App launcher** with fuzzy matching, including Korean initial-consonant (choseong) matching. It lists apps in the standard folders, Finder and macOS's own utilities, plus apps Spotlight has indexed elsewhere (helpers inside `Library` folders and build outputs such as `DerivedData` or `target` folders are skipped). Add other folders under Settings → **일반** (General) → **앱 검색 폴더** (App search folders).
- **Quick calculator** for arithmetic expressions.
- **Instant local document search** over file names, folder paths, outlines, and body text, using SQLite FTS5 (trigram tokenizer).
- **Extension filters**: add `.pdf` or `ext:pdf` to a query to restrict document results to that extension, or click a filter chip under the search field (see [Usage](#usage)).
- **Document indexing** of the home directory with filesystem watching (FSEvents), BLAKE3 change detection, and exclusion rules for system, cloud, hidden, and build folders, plus an hourly incremental rescan as a safety net for changes the file watcher misses.
  - `md`, `txt`, `csv`, `html`, `htm` are parsed natively by the Rust core (html: body text, title and headings via lol_html; scripts and styles are skipped).
  - `hwp`, `hwpx`, `pdf`, `docx`, `xlsx`, `pptx`, `rtf` are parsed on demand by a [kordoc](https://www.npmjs.com/package/kordoc) worker run with Bun.
- **AI natural-language search** (`Tab` in the launcher; `⇧Tab` bypasses the cache): ranks candidates through the `claude` or `codex` CLI, with a local result cache. Optionally, a per-provider gateway base URL can be set in Settings (see [Usage](#usage)).
- **AI memory cards**: batch-generated one-line summaries, tags, and entities per document, stored in a lightweight SQLite-based graph.
- **Quick Look** preview (`⌘Y`), **reveal in Finder** (`⌘Enter`), **copy path** (`⌘C`).
- **Launch at login** is on by default. Change it in Settings → **일반** (General) → **시작 옵션** (Startup) → **로그인 시 bbama 자동 실행**. If macOS requires approval, click **로그인 항목 설정 열기** to open Login Items.
- **Updater**: manual, checksum-verified in-app updates from GitHub releases (Settings → Update); no automatic checks.

## Architecture

```
bbama.app (single native process)
├── Swift 6 UI: menu bar, launcher NSPanel, settings, hotkey (Carbon), FSEvents, Quick Look
├── Rust core (libbbama_core.a, statically linked, C ABI with JSON payloads)
│     scanner + BLAKE3, markdown/txt/csv/html parser, Korean fuzzy matcher,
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
- Network access on the first build: `scripts/fetch-bun.sh` downloads the pinned [Bun](https://bun.sh) binary that is bundled into the app (end users do not need to install Bun).
- Python 3 (used by `build-app.sh` to write the `.icns` file) and `codesign` (ad-hoc signing by default).
- Optional, for AI features: the `claude` (Claude Code) and/or `codex` CLI, already logged in. Default lookup paths are `/opt/homebrew/bin/{claude,codex}`; paths can be changed in Settings.

## Install

1. Download `bbama-<version>-arm64.dmg` from the [latest release](https://github.com/baekenough/bbama/releases/latest) (Apple Silicon, macOS 14+).
2. Open the DMG and drag `bbama.app` into Applications.
3. From 0.1.2 on, the app is signed with a Developer ID and notarized by Apple, so it opens normally after being dragged into Applications. macOS may show its usual one-time confirmation for an app downloaded from the internet. Releases 0.1.1 and earlier are ad-hoc signed and not notarized, so Gatekeeper blocks their first launch. For 0.1.1 and earlier only, use either option:
   - Right-click (Control-click) `bbama.app` in Applications, choose **Open**, then **Open** again.
   - Or remove the quarantine flag: `xattr -dr com.apple.quarantine /Applications/bbama.app`
   - On recent macOS the right-click route may not offer **Open**. In that case, try launching the app once, then go to System Settings → Privacy & Security and click **Open Anyway**.
4. No separate Bun install is needed. bbama bundles the official Bun binary (needed for indexing HWP/PDF/Office documents) at `bbama.app/Contents/MacOS/bun`. In Settings, an empty Bun path means "use the bundled Bun"; setting a path to another executable Bun overrides it. If neither works, the app falls back to searching `/opt/homebrew/bin`, `/usr/local/bin`, `~/.bun/bin`, `~/.local/bin`, and `/usr/bin`, in that order.
5. Optional, for AI search: install the `claude` or `codex` CLI and log in.
6. Optional: grant Full Disk Access (System Settings → Privacy & Security → Full Disk Access) if you want the home folder fully indexed. If Full Disk Access was granted to 0.1.1 or earlier, it may need to be granted again after moving to 0.1.2, because macOS ties the permission to the app's code signature and 0.1.2 is the first Developer ID signed release. Updates from 0.1.2 onward keep the permission, because those releases share the same Developer ID signature.

### Troubleshooting: 0.1.1 will not open after a drag install

0.1.1 bundled four files with Korean (non-ASCII) names. A Finder drag-copy rewrites such names to a different Unicode normalization form, which broke the app's code signature, so a 0.1.1 app installed by dragging it from the DMG may refuse to open. 0.1.2 removes those files, and the build fails if any non-ASCII path remains in the bundle. Copies made by `ditto` (which the in-app updater uses) were not affected.

If you are affected, install 0.1.2 or later. Alternatively, move the broken copy to the Trash and reinstall 0.1.1 with `ditto`:

```bash
ditto "/Volumes/bbama 0.1.1/bbama.app" /Applications/bbama.app
```

## Updating

bbama has a manual in-app updater. It never checks for updates automatically and shows no notifications; it only runs when you ask it to.

1. Open Settings → **업데이트** (Update) and click **업데이트 확인** (Check for updates).
2. If a newer GitHub release exists, its release notes are shown and you can choose to install it.
3. bbama downloads the release DMG, verifies it against the SHA-256 digest of the release asset, then quits, replaces the app, and relaunches.

In-place installation requires bbama to be in a writable location such as `/Applications`; otherwise the updater reports that it cannot install.

The updater first shipped in 0.1.1. If you are on 0.1.0, which has no updater, install 0.1.1 manually once (see [Install](#install)); later updates can then be done in-app.

## Build from source

```bash
# Optional: fetch the pinned Bun (bundled into the app) ahead of time.
# build-app.sh also does this automatically; the first build needs network access.
./scripts/fetch-bun.sh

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

`build-app.sh` runs `cargo build --release`, `swift build -c release`, packages the bundle (with `LSUIElement`, so there is no Dock icon), and code-signs it. It also runs `bun install --frozen-lockfile` in `workers/kordoc` automatically (using the fetched Bun) when `node_modules` is missing, so the manual `( cd workers/kordoc && bun install )` step is no longer required. Signing is done inside-out without `--deep`, ad-hoc by default; any signing or verification error fails the build, and bundles containing non-ASCII paths are refused. `build-dmg.sh` rebuilds the app when `dist/bbama.app` is missing or its version differs from `VERSION`, and verifies the app inside the finished DMG.

### Bundled Bun

`scripts/fetch-bun.sh` downloads the pinned Bun (version 1.4.5, since Bun 1.4 or later is needed to parse the worker's `bun.lock`, which uses lockfile version 2; `bun-darwin-aarch64.zip` from the official [oven-sh/bun](https://github.com/oven-sh/bun) GitHub release), checks its SHA-256 against the release's `SHASUMS256.txt`, checks Oven's code signature, and caches it in `build/cache/bun/<version>/`. The bundled binary keeps Oven's original code signature. Override the version with the `BUN_VERSION` environment variable.

### Optional: Developer ID signing and notarization

The scripts sign ad-hoc by default. Release DMGs starting with 0.1.2 are built with the Developer ID flow described in this section. To produce a Developer ID signed, notarized DMG you need:

- A "Developer ID Application" certificate (Apple Developer Program membership). An "Apple Development" certificate is not enough.
- A notarytool credential profile, set up once. If you omit `--password`, it prompts for an app-specific password:

  ```bash
  xcrun notarytool store-credentials <profile-name> --apple-id <apple-id> --team-id <team-id>
  ```

Then build:

```bash
BBAMA_SIGN_IDENTITY="Developer ID Application: <Name> (<TEAMID>)" \
BBAMA_NOTARY_PROFILE=<profile-name> \
./scripts/build-dmg.sh
```

With an identity set, `build-app.sh` signs nested Mach-O files and the app with the hardened runtime and a secure timestamp (the bundled Bun keeps Oven's signature). When `BBAMA_NOTARY_PROFILE` is set, `build-dmg.sh` works in two stages. First it zips `dist/bbama.app` with `ditto -c -k --keepParent`, submits the zip with `notarytool submit --wait`, requires an Accepted result, and staples the ticket to `dist/bbama.app` (this step is skipped when the app already has a stapled ticket). A ticket stapled only to the DMG does not travel with an app dragged out of it, which is why the app is notarized and stapled first. Then it builds the DMG, signs it, submits it with `notarytool submit --wait`, requires an Accepted result, staples the DMG, and checks it with `spctl`. Its final verification step mounts the DMG and checks the app inside with `codesign --verify`, `stapler validate`, `spctl -a -t exec`, and `syspolicy_check distribution` (only where `syspolicy_check` exists). Setting `BBAMA_NOTARY_PROFILE` without a Developer ID identity is an error. Without these variables, nothing changes from the ad-hoc flow.

Dev builds share the release app's bundle identifier (`com.sangyi.bbama`). If you run an ad-hoc signed dev build on a Mac where the release app is installed, macOS records the folder permissions (Desktop, Documents, Downloads) against the dev build's signature and replaces the release app's record, so the release app has to be granted again or its startup scan waits on a permission prompt. On such a Mac, also run `./scripts/build-app.sh` with `BBAMA_SIGN_IDENTITY` set to the Developer ID identity that signed the installed release app (notarization is not required), so both builds share the existing permissions; a certificate from a different team does not help.

## Usage

1. Launch the app (see [Install](#install) for the first-launch steps); it lives in the menu bar.
2. Press `⌥Space` (or your chosen hotkey) to open the launcher and start typing.
3. Keys in the launcher:

| Key | Action |
| --- | --- |
| `Enter` | Open the file / launch the app |
| `⌘Enter` | Reveal in Finder |
| `⌘Y` | Quick Look preview |
| `⌘C` | Copy path or bookmark URL |
| `⌘K` | Open the action menu for the selected file (open with another app, copy the file or its path, rename, move to Trash, share) |
| `⌘L` / `⇧⌘L` | Show the selection or result in large type / show the entire query |
| `⌘1`–`⌘9` | Open a numbered web search when shown |
| `Tab` | Run AI natural-language search |
| `⇧Tab` | Run AI search, bypassing the cache |

4. Extension filters: a whitespace-separated query word such as `.pdf` or `ext:pdf` (case-insensitive; 1-10 ASCII letters or digits, at least one letter) restricts document results to that extension. Several filters are OR-ed (`.hwp .hwpx 보고`). A query with only filters (for example `.pdf`) lists the most recently modified documents of those types. While a filter is present, apps and the calculator are not shown. Words such as `img.shields.io` or `a.pdf` are not filters.

   Filter chips under the search field: PDF (`.pdf`), HWP (`.hwp .hwpx`), Word (`.docx .doc`), Excel (`.xlsx .xls`), PowerPoint (`.pptx .ppt`), Markdown (`.md`), Text (`.txt`). Clicking a chip adds or removes its filter words in the query; typing the words by hand also highlights the chip.

   Date, folder and type filters can be combined with extension filters and search words, for example `.pdf 견적서 최근7일 폴더:위탁`:

   | Filter | Examples |
   | --- | --- |
   | Modified date | `오늘`, `어제`, `이번주`, `지난달`, `작년`, `최근7일`, `최근3개월`, `날짜:2026-11`, `날짜:2026-11-03` |
   | Folder path contains | `폴더:위탁`, `in:Downloads`, `폴더:"마켓 상품"` (quote names with spaces) |
   | Document type | `엑셀:`, `한글:`, `워드:`, `pdf:`, `형식:엑셀,pdf` |

5. For AI features, pick `claude` or `codex` in Settings and make sure the CLI is installed and logged in.
6. Optional AI gateway: in Settings → **AI 엔진** (AI engine), each provider has a **게이트웨이 주소 (Base URL)** (gateway base URL) field. Leave it empty to use no gateway.
   - Claude: the address is passed as the `ANTHROPIC_BASE_URL` environment variable (example: `http://127.0.0.1:3425`).
   - Codex: the address is passed as `-c openai_base_url="…"` while `--ignore-user-config` stays on (example: `http://127.0.0.1:10100/v1`).
   - The CLIs' own user settings (hooks, MCP servers, plugins) are still not loaded; only this address is passed.
   - Document file names and excerpts used for AI search and memory cards are sent to that gateway, so enter only addresses you trust.
   - Only http(s) URLs are accepted. Invalid input shows an inline error and the CLI is not run.
   - AI search cache entries are kept separate per gateway.

### Launcher tools

| Type | What happens |
| --- | --- |
| `~/Documents/` or `/Applications/` | Browse a folder. Press → to enter a folder and ← to go up. |
| `n 검색어`, `g 검색어`, `y 검색어` | Search the web with Naver, Google or YouTube. The web search appears at the top; press Enter to open it. See [Web search keywords](#web-search-keywords). |
| `bm 검색어` | Search browser bookmarks locally. Chromium history is opt-in under **인덱싱**. |
| `:하트` or `;keyword` | Paste an emoji or saved snippet into the previous app. Use ⌘Enter to copy only. Automatic snippet expansion in other apps is off by default. |
| `cb`, `클립` or `cb 검색어` | List or search the clipboard history. Off by default; turn it on under **클립보드**. The history is stored only on this Mac. |
| `wc 안녕하세요` or `글자수` | Count the typed text or, with no argument, the clipboard text. |
| `맞춤법 문장` | Check spelling on this Mac. If you opt into Naver in **일반**, typed text is sent after a pause. The bare keyword always checks clipboard text locally. |
| `dkssud`, `한영 hello`, `30평`, `10kg` | Convert a keyboard-layout typo or a measurement. Enter copies the result. |
| `1억2천 + 500만` | Calculate with Korean number units. |
| `1298000 부가세` or `공급가 1180000` | Split a VAT-inclusive total, or add 10% VAT to a supply price. |
| `1298000 한글` | Write an amount in words for documents such as quotes and contracts. |
| `오늘+45일`, `오늘+10영업일`, `12/30까지` | Calculate a date, a business day or a D-day. Korean public holidays are included for 2025–2028. |
| `100 eur`, `$250`, `5만원 usd` | Convert currency using Hana Bank rates. Off by default; turn it on under **일반 → 환율 계산**. Only today's date is sent to the bank, not the query. |
| `택배 6894-1234-5678` | Choose a carrier and press Enter to open the tracking page. |
| `sc 이름` or `단축어 이름` | Run a macOS Shortcut. Option-Enter passes text after the name as input. |
| `quit 앱이름` | Request that an app quit. Force quitting requires two Option-Enter presses. |
| `잠금`, `잠자기`, `꺼내기`, `재시작` | Run a system command. Restart, shutdown, logout and emptying Trash require a second Enter within five seconds. |

Web pages that bbama opens (web search results, parcel tracking pages, bookmarks and history) open in a browser that is already running: the bookmark's own browser if it is running, otherwise the default browser if it is running, otherwise the most recently used running browser. The default browser is launched only when no browser is running. `⌘Enter` on a bookmark always opens it in the default browser. Local files, including `.html` files, open as before.

#### Web search keywords

Type a keyword, a space and the search text, for example `n 견적서 양식`. The default keywords are:

| Keyword | Site |
| --- | --- |
| `n` | Naver |
| `g` | Google |
| `y` | YouTube |

Change, add or turn off keywords under **일반 → 웹 검색 키워드**. The URL must contain `{query}`, which is replaced with the search text. For example, the keyword `gh` with the URL `https://github.com/search?q={query}` lets you search GitHub with `gh bbama`.

When a normal search has no results, bbama offers web searches in the order configured under **일반 → 웹 검색 키워드**. Opening a web result sends the query to that site. Turn off fallback searches there if you prefer, or turn on **결과가 있어도 맨 아래에 웹 검색 보여주기** to also list them below local results.

#### Permissions

Paste automation and the screen-lock shortcut require Accessibility permission. macOS may also ask for Automation permission when you run a system command. You can disable system commands, app quitting and Shortcuts individually under **일반 → 런처 명령**.

## Data location

Settings (`settings.json`), snippets (`snippets.json`) and the index database (`index.db`) are stored under `~/Library/Application Support/bbama/`.

The first launch with index schema v2 converts the existing SQLite index in place. Quit the previous app and back up the data directory before upgrading. The conversion verifies each document's sections before committing. To downgrade, quit bbama and restore the pre-upgrade backup before opening an older build.

bbama automatically reclaims unused space after indexing when enough pages are free. To compact the database immediately, use **설정 → 상태 · 캐시 → DB 최적화**.

## Project layout

```
bbama/
├── Sources/
│   ├── CBbamaCore/     # modulemap for the Rust C header
│   └── bbama/          # Swift app: App, Bridge, Launcher, Indexing, Search, AI
├── core/               # Rust crate bbama-core (staticlib): db, scanner, parser, search
├── workers/kordoc/     # Bun worker that parses HWP/PDF/Office documents
├── scripts/            # build-core.sh, build-app.sh, build-dmg.sh, fetch-bun.sh, icon/DMG helpers
├── docs/               # PRD.md, ARCHITECTURE.md
├── assets/             # app icon source
└── Package.swift
```

## Third-party software

bbama bundles [Bun](https://github.com/oven-sh/bun), which is MIT licensed. See its [license](https://github.com/oven-sh/bun/blob/main/LICENSE.md).

The emoji search table uses [Unicode CLDR annotations](https://github.com/unicode-org/cldr-json) and Unicode emoji data under the [Unicode License v3](docs/UNICODE-LICENSE.txt).

## License

Released under the [MIT License](LICENSE).
