# bbama

[English](README.md) | **한국어**

앱 실행, 계산기, 즉석 파일 검색 같은 일상 작업에서 Spotlight를 대신하는 가볍고 네이티브한 macOS 메뉴 막대 런처입니다. 이미 설치해 둔 AI CLI(`claude` 또는 `codex`)를 사용해 막연한 자연어 설명만으로도 문서를 찾을 수 있습니다. 한국어 오피스 형식(HWP/HWPX, PDF, DOCX, XLSX, PPTX)을 색인하며, 벡터 임베딩은 사용하지 않습니다.

## 기능

- **전역 단축키 런처**: `⌥Space`(기본값) 또는 `⌘Space`로 여는 플로팅 패널입니다. 단축키는 설정에서 선택할 수 있습니다(`⌘Space`를 쓰려면 먼저 Spotlight의 `⌘Space` 단축키를 해제하십시오).
- **앱 런처**: 한글 초성 검색을 포함한 퍼지 매칭을 지원합니다. 표준 폴더의 앱, Finder, macOS 자체 유틸리티와 함께 Spotlight가 다른 위치에서 색인한 앱도 보여줍니다(`Library` 폴더 안의 헬퍼와 `DerivedData`, `target` 폴더 같은 빌드 산출물은 건너뜁니다). 다른 폴더는 설정 → **일반** → **앱 검색 폴더**에서 추가합니다.
- **빠른 계산기**: 사칙연산 수식을 계산합니다.
- **즉석 로컬 문서 검색**: SQLite FTS5(trigram 토크나이저)를 사용해 파일 이름, 폴더 경로, 개요, 본문 텍스트를 검색합니다.
- **확장자 필터**: 검색어에 `.pdf` 또는 `ext:pdf`를 넣으면 문서 결과가 해당 확장자로 제한됩니다. 검색창 아래의 필터 칩을 클릭해도 됩니다([사용법](#사용법) 참고).
- **문서 색인**: 홈 디렉터리를 색인합니다. 파일 시스템 감시(FSEvents), BLAKE3 변경 감지, 시스템·클라우드·숨김·빌드 폴더 제외 규칙을 사용하며, 파일 감시가 놓친 변경에 대비해 한 시간마다 증분 재스캔을 실행합니다.
  - `md`, `txt`, `csv`, `html`, `htm`은 Rust 코어가 직접 파싱합니다(html은 lol_html로 본문 텍스트, 제목, 머리글을 추출하며 스크립트와 스타일은 건너뜁니다).
  - `hwp`, `hwpx`, `pdf`, `docx`, `xlsx`, `pptx`, `rtf`는 필요할 때 Bun으로 실행하는 [kordoc](https://www.npmjs.com/package/kordoc) 워커가 파싱합니다.
- **AI 자연어 검색**(런처에서 `Tab`, `⇧Tab`은 캐시 우회): `claude` 또는 `codex` CLI로 후보의 순위를 매기며, 결과는 로컬에 캐시합니다. 원하면 설정에서 제공자별 게이트웨이 주소(Base URL)를 지정할 수 있습니다([사용법](#사용법) 참고).
- **AI 기억 카드**: 문서별 한 줄 요약, 태그, 개체를 일괄 생성해 가벼운 SQLite 기반 그래프에 저장합니다.
- **훑어보기**(`⌘Y`), **Finder에서 보기**(`⌘Enter`), **경로 복사**(`⌘C`)를 지원합니다.
- **로그인 시 자동 실행**은 기본으로 켜져 있습니다. 설정 → **일반** → **시작 옵션** → **로그인 시 bbama 자동 실행**에서 바꿀 수 있습니다. macOS가 승인을 요구하면 **로그인 항목 설정 열기**를 클릭해 로그인 항목을 여십시오.
- **업데이터**: GitHub 릴리스에서 체크섬을 검증해 앱 안에서 수동으로 업데이트합니다(설정 → **업데이트**). 자동 확인은 하지 않습니다.

## 아키텍처

```
bbama.app (단일 네이티브 프로세스)
├── Swift 6 UI: 메뉴 막대, 런처 NSPanel, 설정, 단축키(Carbon), FSEvents, Quick Look
├── Rust 코어 (libbbama_core.a, 정적 링크, JSON 페이로드를 쓰는 C ABI)
│     스캐너 + BLAKE3, markdown/txt/csv/html 파서, 한글 퍼지 매처,
│     계산기, SQLite (FTS5 + 그래프), 검색/카탈로그
└── 필요할 때만 띄우는 자식 프로세스 (필요 시 시작한 뒤 종료)
      ├── bun workers/kordoc/kordoc-worker.mjs   (바이너리 문서 파싱)
      └── claude / codex CLI                     (자연어 검색, 기억 카드)
```

FFI 인터페이스, SQLite 스키마, AI 어댑터의 자세한 내용은 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)를, 제품 사양은 [docs/PRD.md](docs/PRD.md)를 참고하십시오.

## 요구 사항

- macOS 14 이상(`Package.swift` 플랫폼 `.macOS(.v14)`, 빌드 스크립트는 `MACOSX_DEPLOYMENT_TARGET=14.0`을 설정합니다). DMG 스크립트가 산출물 이름에 `arm64`를 붙이므로 Apple Silicon이 의도한 대상입니다.
- `swift-tools-version: 6.0`을 지원하는 Swift 툴체인(Swift 6이 포함된 Xcode).
- `cargo`가 포함된 Rust 툴체인(크레이트는 edition 2024를 사용합니다).
- 첫 빌드에는 네트워크 연결이 필요합니다. `scripts/fetch-bun.sh`가 앱에 함께 담을 고정 버전 [Bun](https://bun.sh) 바이너리를 내려받습니다(최종 사용자는 Bun을 설치할 필요가 없습니다).
- Python 3(`build-app.sh`가 `.icns` 파일을 작성할 때 사용)과 `codesign`(기본은 ad-hoc 서명).
- AI 기능을 쓰려면(선택) 로그인까지 마친 `claude`(Claude Code) 및/또는 `codex` CLI가 필요합니다. 기본 탐색 경로는 `/opt/homebrew/bin/{claude,codex}`이며, 경로는 설정에서 바꿀 수 있습니다.

## 설치

1. [최신 릴리스](https://github.com/baekenough/bbama/releases/latest)에서 `bbama-<version>-arm64.dmg`를 내려받습니다(Apple Silicon, macOS 14 이상).
2. DMG를 열고 `bbama.app`을 응용 프로그램 폴더로 드래그합니다.
3. 0.1.2부터 앱은 Developer ID로 서명되고 Apple의 공증을 받으므로, 응용 프로그램 폴더로 드래그한 뒤 정상적으로 열립니다. 인터넷에서 내려받은 앱에 대해 macOS가 평소처럼 한 번 확인을 요청할 수 있습니다. 0.1.1 이하 릴리스는 ad-hoc 서명이며 공증되지 않아 Gatekeeper가 첫 실행을 차단합니다. 0.1.1 이하에서만 다음 방법 중 하나를 사용하십시오.
   - 응용 프로그램 폴더에서 `bbama.app`을 우클릭(Control-클릭)하고 **열기**를 선택한 다음 다시 **열기**를 선택합니다.
   - 또는 격리 속성을 제거합니다. `xattr -dr com.apple.quarantine /Applications/bbama.app`
   - 최신 macOS에서는 우클릭 방식에 **열기**가 나타나지 않을 수 있습니다. 이 경우 앱 실행을 한 번 시도한 뒤 시스템 설정 → 개인정보 보호 및 보안(Privacy & Security)에서 **그래도 열기**(Open Anyway)를 클릭합니다.
4. Bun을 따로 설치할 필요가 없습니다. bbama는 공식 Bun 바이너리(HWP/PDF/오피스 문서 색인에 필요)를 `bbama.app/Contents/MacOS/bun`에 함께 담고 있습니다. 설정에서 Bun 경로를 비워 두면 "내장 Bun 사용"을 뜻하며, 실행 가능한 다른 Bun의 경로를 지정하면 그 Bun을 우선합니다. 둘 다 동작하지 않으면 앱은 `/opt/homebrew/bin`, `/usr/local/bin`, `~/.bun/bin`, `~/.local/bin`, `/usr/bin`을 이 순서대로 탐색합니다.
5. AI 검색을 쓰려면(선택) `claude` 또는 `codex` CLI를 설치하고 로그인합니다.
6. 홈 폴더 전체를 색인하려면(선택) 전체 디스크 접근 권한(Full Disk Access)을 허용합니다(시스템 설정 → 개인정보 보호 및 보안 → 전체 디스크 접근 권한). 0.1.1 이하에 전체 디스크 접근 권한을 허용했다면 0.1.2로 옮긴 뒤 다시 허용해야 할 수 있습니다. macOS는 권한을 앱의 코드 서명에 연결하며, 0.1.2가 Developer ID로 서명한 첫 릴리스이기 때문입니다. 0.1.2 이후의 업데이트는 같은 Developer ID 서명을 공유하므로 권한이 유지됩니다.

### 문제 해결: 드래그로 설치한 0.1.1이 열리지 않는 경우

0.1.1에는 한글(비 ASCII) 이름의 파일 네 개가 담겨 있었습니다. Finder의 드래그 복사는 이런 이름을 다른 유니코드 정규화 형식으로 바꿔 쓰는데, 이 때문에 앱의 코드 서명이 깨졌습니다. 그래서 DMG에서 드래그해 설치한 0.1.1 앱은 열리지 않을 수 있습니다. 0.1.2에서는 이 파일들을 제거했으며, 번들에 비 ASCII 경로가 남아 있으면 빌드가 실패합니다. `ditto`로 만든 복사본(앱 내 업데이터가 사용하는 방식)은 영향을 받지 않습니다.

이 문제가 발생했다면 0.1.2 이상을 설치하십시오. 또는 깨진 복사본을 휴지통으로 옮기고 `ditto`로 0.1.1을 다시 설치하십시오.

```bash
ditto "/Volumes/bbama 0.1.1/bbama.app" /Applications/bbama.app
```

## 업데이트

bbama에는 수동 방식의 앱 내 업데이터가 있습니다. 업데이트를 자동으로 확인하지 않고 알림도 표시하지 않으며, 사용자가 요청할 때만 실행됩니다.

1. 설정 → **업데이트**를 열고 **업데이트 확인**을 클릭합니다.
2. 더 새로운 GitHub 릴리스가 있으면 릴리스 노트가 표시되며, 설치 여부를 선택할 수 있습니다.
3. bbama가 릴리스 DMG를 내려받아 릴리스 자산의 SHA-256 다이제스트와 대조해 검증한 다음, 종료하고 앱을 교체한 뒤 다시 실행합니다.

제자리 설치를 하려면 bbama가 `/Applications`처럼 쓰기 가능한 위치에 있어야 합니다. 그렇지 않으면 업데이터가 설치할 수 없다고 알려 줍니다.

업데이터는 0.1.1에 처음 포함되었습니다. 업데이터가 없는 0.1.0을 사용 중이라면 0.1.1을 한 번 직접 설치하십시오([설치](#설치) 참고). 이후 업데이트는 앱 안에서 할 수 있습니다.

## 소스에서 빌드

```bash
# 선택: 고정 버전 Bun(앱에 함께 담김)을 미리 내려받습니다.
# build-app.sh도 이 작업을 자동으로 수행하며, 첫 빌드에는 네트워크 연결이 필요합니다.
./scripts/fetch-bun.sh

# Rust 코어만 빌드합니다 (core/target/release/libbbama_core.a)
./scripts/build-core.sh

# 전체 앱 번들을 빌드합니다 -> dist/bbama.app
./scripts/build-app.sh

# DMG 설치 파일을 빌드합니다 -> dist/bbama-<version>-arm64.dmg
# (두 빌드 스크립트 모두 루트의 VERSION 파일에서 버전을 읽습니다)
./scripts/build-dmg.sh

# 실행
open dist/bbama.app
```

`build-app.sh`는 `cargo build --release`와 `swift build -c release`를 실행하고, 번들을 패키징한 뒤(`LSUIElement`를 사용하므로 Dock 아이콘이 없습니다) 코드 서명합니다. `node_modules`가 없으면 `workers/kordoc`에서 (내려받은 Bun으로) `bun install --frozen-lockfile`도 자동으로 실행하므로, `( cd workers/kordoc && bun install )`을 직접 실행하는 단계는 더 이상 필요하지 않습니다. 서명은 `--deep` 없이 안쪽부터 바깥쪽 순서로 하며 기본은 ad-hoc입니다. 서명이나 검증에 오류가 있으면 빌드가 실패하고, 비 ASCII 경로가 포함된 번들은 거부됩니다. `build-dmg.sh`는 `dist/bbama.app`이 없거나 버전이 `VERSION`과 다르면 앱을 다시 빌드하며, 완성된 DMG 안의 앱을 검증합니다.

### 내장 Bun

`scripts/fetch-bun.sh`는 고정 버전 Bun을 내려받습니다. 버전은 1.4.5인데, 워커의 `bun.lock`이 lockfile 버전 2를 사용해 이를 파싱하려면 Bun 1.4 이상이 필요하기 때문입니다. 공식 [oven-sh/bun](https://github.com/oven-sh/bun) GitHub 릴리스의 `bun-darwin-aarch64.zip`을 받아 릴리스의 `SHASUMS256.txt`로 SHA-256을 확인하고, Oven의 코드 서명을 확인한 뒤 `build/cache/bun/<version>/`에 캐시합니다. 내장 바이너리는 Oven의 원본 코드 서명을 그대로 유지합니다. 버전은 `BUN_VERSION` 환경 변수로 바꿀 수 있습니다.

### 선택: Developer ID 서명과 공증

스크립트는 기본적으로 ad-hoc 서명을 합니다. 0.1.2부터 릴리스 DMG는 이 절에서 설명하는 Developer ID 절차로 빌드합니다. Developer ID로 서명하고 공증한 DMG를 만들려면 다음이 필요합니다.

- "Developer ID Application" 인증서(Apple Developer Program 멤버십 필요). "Apple Development" 인증서로는 충분하지 않습니다.
- 한 번만 설정하면 되는 notarytool 자격 증명 프로필. `--password`를 생략하면 앱 암호를 입력하라고 묻습니다.

  ```bash
  xcrun notarytool store-credentials <profile-name> --apple-id <apple-id> --team-id <team-id>
  ```

그다음 빌드합니다.

```bash
BBAMA_SIGN_IDENTITY="Developer ID Application: <Name> (<TEAMID>)" \
BBAMA_NOTARY_PROFILE=<profile-name> \
./scripts/build-dmg.sh
```

서명 ID를 지정하면 `build-app.sh`는 내부의 Mach-O 파일과 앱을 hardened runtime과 보안 타임스탬프를 적용해 서명합니다(내장 Bun은 Oven의 서명을 유지합니다). `BBAMA_NOTARY_PROFILE`을 지정하면 `build-dmg.sh`는 두 단계로 동작합니다. 먼저 `ditto -c -k --keepParent`로 `dist/bbama.app`을 압축해 `notarytool submit --wait`로 제출하고, Accepted 결과를 확인한 뒤 `dist/bbama.app`에 티켓을 첨부(staple)합니다(앱에 이미 티켓이 첨부되어 있으면 이 단계는 건너뜁니다). DMG에만 첨부한 티켓은 DMG에서 드래그해 꺼낸 앱을 따라가지 않기 때문에 앱을 먼저 공증하고 티켓을 첨부합니다. 그다음 DMG를 빌드해 서명하고, `notarytool submit --wait`로 제출해 Accepted 결과를 확인한 뒤, DMG에 티켓을 첨부하고 `spctl`로 확인합니다. 마지막 검증 단계에서는 DMG를 마운트해 안의 앱을 `codesign --verify`, `stapler validate`, `spctl -a -t exec`, `syspolicy_check distribution`(`syspolicy_check`가 있는 경우에만)으로 검사합니다. Developer ID 서명 ID 없이 `BBAMA_NOTARY_PROFILE`만 지정하면 오류입니다. 이 변수들이 없으면 ad-hoc 절차와 달라지는 것이 없습니다.

개발 빌드는 릴리스 앱과 번들 식별자(`com.sangyi.bbama`)가 같습니다. 릴리스 앱이 설치된 Mac에서 ad-hoc 서명한 개발 빌드를 실행하면, macOS가 폴더 권한(데스크탑, 문서, 다운로드)을 개발 빌드의 서명 기준으로 기록해 릴리스 앱의 기록을 덮어씁니다. 따라서 릴리스 앱에 권한을 다시 허용해야 하며, 그러지 않으면 시작 시 스캔이 권한 요청창에서 대기합니다. 이런 Mac에서는 `./scripts/build-app.sh`를 실행할 때도 설치된 릴리스 앱을 서명한 Developer ID 서명 ID를 `BBAMA_SIGN_IDENTITY`에 지정해(공증은 필요 없습니다) 두 빌드가 기존 권한을 공유하게 하십시오. 다른 팀의 인증서로는 해결되지 않습니다.

## 사용법

1. 앱을 실행합니다(첫 실행 절차는 [설치](#설치) 참고). 앱은 메뉴 막대에 상주합니다.
2. `⌥Space`(또는 선택한 단축키)를 눌러 런처를 열고 입력을 시작합니다.
3. 런처의 키:

| 키 | 동작 |
| --- | --- |
| `Enter` | 파일 열기 / 앱 실행 |
| `⌘Enter` | Finder에서 보기 |
| `⌘Y` | 훑어보기 |
| `⌘C` | 경로 또는 북마크 URL 복사 |
| `⌘K` | 선택한 파일의 동작 메뉴 열기(다른 앱으로 열기, 파일 또는 경로 복사, 이름 변경, 휴지통으로 이동, 공유) |
| `⌘L` / `⇧⌘L` | 선택 항목이나 결과를 큰 글자로 보기 / 검색어 전체 보기 |
| `⌘1`–`⌘9` | 번호가 붙은 웹 검색이 표시될 때 해당 검색 열기 |
| `Tab` | AI 자연어 검색 실행 |
| `⇧Tab` | 캐시를 우회해 AI 검색 실행 |

4. 확장자 필터: `.pdf`나 `ext:pdf`처럼 공백으로 구분한 검색 단어(대소문자 구분 없음, ASCII 문자 또는 숫자 1~10자이며 문자가 하나 이상 있어야 함)는 문서 결과를 해당 확장자로 제한합니다. 필터를 여러 개 쓰면 OR 조건으로 묶입니다(`.hwp .hwpx 보고`). 필터만 있는 검색어(예: `.pdf`)는 해당 형식의 문서를 최근 수정순으로 보여줍니다. 필터가 있는 동안에는 앱과 계산기가 표시되지 않습니다. `img.shields.io`나 `a.pdf` 같은 단어는 필터가 아닙니다.

   검색창 아래의 필터 칩: PDF(`.pdf`), HWP(`.hwp .hwpx`), Word(`.docx .doc`), Excel(`.xlsx .xls`), PowerPoint(`.pptx .ppt`), Markdown(`.md`), Text(`.txt`). 칩을 클릭하면 검색어에 해당 필터 단어가 추가되거나 제거됩니다. 단어를 직접 입력해도 칩이 강조 표시됩니다.

   날짜, 폴더, 형식 필터는 확장자 필터 및 검색 단어와 함께 쓸 수 있습니다. 예: `.pdf 견적서 최근7일 폴더:위탁`

   | 필터 | 예시 |
   | --- | --- |
   | 수정 날짜 | `오늘`, `어제`, `이번주`, `지난달`, `작년`, `최근7일`, `최근3개월`, `날짜:2026-11`, `날짜:2026-11-03` |
   | 폴더 경로 포함 | `폴더:위탁`, `in:Downloads`, `폴더:"마켓 상품"`(공백이 있는 이름은 따옴표로 묶음) |
   | 문서 형식 | `엑셀:`, `한글:`, `워드:`, `pdf:`, `형식:엑셀,pdf` |

5. AI 기능을 쓰려면 설정에서 `claude` 또는 `codex`를 선택하고, 해당 CLI가 설치되어 있으며 로그인된 상태인지 확인합니다.
6. 선택 사항인 AI 게이트웨이: 설정 → **AI 엔진**에서 제공자마다 **게이트웨이 주소 (Base URL)** 입력란이 있습니다. 게이트웨이를 쓰지 않으려면 비워 두십시오.
   - Claude: 주소를 `ANTHROPIC_BASE_URL` 환경 변수로 전달합니다(예: `http://127.0.0.1:3425`).
   - Codex: `--ignore-user-config`를 켠 상태에서 주소를 `-c openai_base_url="…"`로 전달합니다(예: `http://127.0.0.1:10100/v1`).
   - CLI 자체의 사용자 설정(hooks, MCP 서버, 플러그인)은 여전히 불러오지 않으며, 이 주소만 전달합니다.
   - AI 검색과 기억 카드에 사용하는 문서 파일 이름과 발췌문이 해당 게이트웨이로 전송되므로, 신뢰하는 주소만 입력하십시오.
   - http(s) URL만 허용합니다. 잘못 입력하면 입력란에 오류가 표시되고 CLI를 실행하지 않습니다.
   - AI 검색 캐시 항목은 게이트웨이별로 분리해 보관합니다.

### 런처 도구

| 입력 | 동작 |
| --- | --- |
| `~/Documents/` 또는 `/Applications/` | 폴더를 탐색합니다. →를 누르면 폴더로 들어가고 ←를 누르면 상위로 올라갑니다. |
| `n 검색어`, `g 검색어`, `y 검색어` | 네이버, Google, YouTube에서 웹 검색을 합니다. 웹 검색 항목이 맨 위에 나타나며 Enter를 눌러 엽니다. [웹 검색 키워드](#웹-검색-키워드)를 참고하십시오. |
| `bm 검색어` | 브라우저 북마크를 로컬에서 검색합니다. Chromium 방문 기록은 **인덱싱**에서 직접 켜야 검색됩니다. |
| `:하트` 또는 `;keyword` | 이모지나 저장한 스니펫을 직전에 쓰던 앱에 붙여넣습니다. 복사만 하려면 ⌘Enter를 누릅니다. 다른 앱에서의 자동 스니펫 확장은 기본으로 꺼져 있습니다. |
| `cb`, `클립` 또는 `cb 검색어` | 클립보드 기록을 나열하거나 검색합니다. 기본으로 꺼져 있으며 **클립보드**에서 켭니다. 기록은 이 Mac에만 저장됩니다. |
| `wc 안녕하세요` 또는 `글자수` | 입력한 텍스트의 글자 수를 세며, 인수가 없으면 클립보드 텍스트를 셉니다. |
| `맞춤법 문장` | 이 Mac에서 맞춤법을 검사합니다. **일반**에서 네이버 사용을 선택하면 입력을 잠시 멈췄을 때 입력한 텍스트가 전송됩니다. 키워드만 입력하면 항상 클립보드 텍스트를 로컬에서 검사합니다. |
| `dkssud`, `한영 hello`, `30평`, `10kg` | 자판 배열 오타나 단위를 변환합니다. Enter를 누르면 결과를 복사합니다. |
| `1억2천 + 500만` | 한국어 수 단위로 계산합니다. |
| `1298000 부가세` 또는 `공급가 1180000` | 부가세 포함 금액을 분리하거나, 공급가에 부가세 10%를 더합니다. |
| `1298000 한글` | 견적서나 계약서 같은 문서에 쓸 수 있도록 금액을 한글로 표기합니다. |
| `오늘+45일`, `오늘+10영업일`, `12/30까지` | 날짜, 영업일 또는 D-day를 계산합니다. 2025~2028년의 대한민국 공휴일이 반영되어 있습니다. |
| `100 eur`, `$250`, `5만원 usd` | 하나은행 환율로 통화를 환산합니다. 기본으로 꺼져 있으며 **일반 → 환율 계산**에서 켭니다. 은행에는 검색어가 아니라 오늘 날짜만 전송됩니다. |
| `택배 6894-1234-5678` | 택배사를 선택하고 Enter를 누르면 배송 조회 페이지가 열립니다. |
| `sc 이름` 또는 `단축어 이름` | macOS 단축어를 실행합니다. Option-Enter를 누르면 이름 뒤의 텍스트를 입력으로 전달합니다. |
| `quit 앱이름` | 앱에 종료를 요청합니다. 강제 종료하려면 Option-Enter를 두 번 눌러야 합니다. |
| `잠금`, `잠자기`, `꺼내기`, `재시작` | 시스템 명령을 실행합니다. 재시동, 시스템 종료, 로그아웃, 휴지통 비우기는 5초 안에 Enter를 한 번 더 눌러야 합니다. |

bbama가 여는 웹 페이지(웹 검색 결과, 택배 조회 페이지, 북마크와 방문 기록)는 이미 실행 중인 브라우저에서 열립니다. 북마크를 가져온 브라우저가 실행 중이면 그 브라우저, 아니면 기본 브라우저가 실행 중이면 기본 브라우저, 그것도 아니면 가장 최근에 사용한 실행 중인 브라우저에서 엽니다. 실행 중인 브라우저가 하나도 없을 때만 기본 브라우저를 실행합니다. 북마크에서 `⌘Enter`를 누르면 항상 기본 브라우저에서 엽니다. `.html` 파일을 포함한 로컬 파일은 기존과 같은 방식으로 엽니다.

#### 웹 검색 키워드

키워드, 공백, 검색할 텍스트 순으로 입력합니다. 예: `n 견적서 양식`. 기본 키워드는 다음과 같습니다.

| 키워드 | 사이트 |
| --- | --- |
| `n` | 네이버 |
| `g` | Google |
| `y` | YouTube |

키워드는 **일반 → 웹 검색 키워드**에서 변경, 추가하거나 끌 수 있습니다. URL에는 `{query}`가 반드시 있어야 하며, 이 부분이 검색할 텍스트로 바뀝니다. 예를 들어 키워드 `gh`에 URL `https://github.com/search?q={query}`를 지정하면 `gh bbama`로 GitHub을 검색할 수 있습니다.

일반 검색에 결과가 없으면 bbama는 **일반 → 웹 검색 키워드**에 설정한 순서대로 웹 검색을 제안합니다. 웹 결과를 열면 검색어가 해당 사이트로 전송됩니다. 원하지 않으면 같은 곳에서 대체 검색을 끌 수 있고, **결과가 있어도 맨 아래에 웹 검색 보여주기**를 켜면 로컬 결과 아래에도 웹 검색이 나열됩니다.

#### 권한

붙여넣기 자동화와 화면 잠금 단축키에는 손쉬운 사용(Accessibility) 권한이 필요합니다. 시스템 명령을 실행할 때 macOS가 자동화(Automation) 권한을 요청할 수도 있습니다. 시스템 명령, 앱 종료, 단축어는 **일반 → 런처 명령**에서 각각 끌 수 있습니다.

## 데이터 위치

설정(`settings.json`), 스니펫(`snippets.json`), 색인 데이터베이스(`index.db`)는 `~/Library/Application Support/bbama/`에 저장됩니다.

색인 스키마 v2를 사용하는 버전을 처음 실행하면 기존 SQLite 색인을 그 자리에서 변환합니다. 업그레이드하기 전에 이전 앱을 종료하고 데이터 디렉터리를 백업하십시오. 변환 과정에서는 커밋하기 전에 각 문서의 섹션을 검증합니다. 다운그레이드하려면 bbama를 종료하고, 이전 빌드를 열기 전에 업그레이드 전 백업을 복원하십시오.

bbama는 색인 후 빈 페이지가 충분히 쌓이면 사용하지 않는 공간을 자동으로 회수합니다. 데이터베이스를 바로 압축하려면 **설정 → 상태 · 캐시 → DB 최적화**를 사용하십시오.

## 프로젝트 구조

```
bbama/
├── Sources/
│   ├── CBbamaCore/     # Rust C 헤더용 modulemap
│   └── bbama/          # Swift 앱: App, Bridge, Launcher, Indexing, Search, AI
├── core/               # Rust 크레이트 bbama-core (staticlib): db, scanner, parser, search
├── workers/kordoc/     # HWP/PDF/오피스 문서를 파싱하는 Bun 워커
├── scripts/            # build-core.sh, build-app.sh, build-dmg.sh, fetch-bun.sh, 아이콘/DMG 도우미
├── docs/               # PRD.md, ARCHITECTURE.md
├── assets/             # 앱 아이콘 원본
└── Package.swift
```

## 서드파티 소프트웨어

bbama는 MIT 라이선스인 [Bun](https://github.com/oven-sh/bun)을 함께 배포합니다. Bun의 [라이선스](https://github.com/oven-sh/bun/blob/main/LICENSE.md)를 참고하십시오.

이모지 검색 표는 [Unicode License v3](docs/UNICODE-LICENSE.txt)에 따라 [Unicode CLDR annotations](https://github.com/unicode-org/cldr-json)와 Unicode 이모지 데이터를 사용합니다.

## 라이선스

[MIT License](LICENSE)에 따라 배포됩니다.
