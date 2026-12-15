# bbama — 시스템 아키텍처 및 상세 설계서

이 문서는 [PRD.md](file:///Users/sangyi/workspace/private/bbama/docs/PRD.md)의 요구사항을 **Swift 6 네이티브 UI + Rust 코어(`bbama-core` 정적 라이브러리) + Zero-Idle 온디맨드 워커** 구조로 구현하기 위한 기술 아키텍처, FFI 경계, 데이터 스키마 및 검색 파이프라인을 정의합니다.

---

## 1. 시스템 전체 아키텍처

```mermaid
flowchart TB
    subgraph SingleProcess["bbama.app (단일 네이티브 프로세스: ~20-35MB RAM, Idle CPU 0%)"]
        subgraph SwiftLayer["Swift 6 UI & macOS Shell"]
            MenuBar["MenuBarExtra + Settings UI"]
            Hotkey["Global Hotkey (Carbon)"]
            Panel["Launcher NSPanel + QuickLook"]
            AppScan["AppBundleScanner & NSWorkspace"]
            FSWatch["FSEventsWatcher"]
            Orch["Indexing & Search Coordinator"]
        end

        subgraph RustCore["libbbama_core.a (Rust 정적 링크, C ABI FFI, IPC 0ms)"]
            Scanner["Fast Walk + PathFilter + BLAKE3"]
            Parser["Native MD/TXT/CSV Parser & Chunker"]
            Fuzzy["한글 초성/자모 분해 & 퍼지 스코어러"]
            Calc["경량 수식 계산기"]
            SearchEngine["FTS5 + Graph + Catalog Builder"]
            SQLite[("SQLite index.db (rusqlite bundled, WAL + FTS5)")]
        end
    end

    subgraph OnDemand["온디맨드 단발성 워커 (실행 후 즉시 종료, Idle RAM 0MB)"]
        Kordoc["bun kordoc-worker.mjs (HWP/HWPX/PDF/DOCX/XLSX/PPTX)"]
        Claude["claude -p --output-format json ..."]
        Codex["codex exec --ephemeral --output-schema ..."]
    end

    Hotkey --> Panel
    Panel --> Orch
    Orch <-->|"C-FFI (JSON)"| RustCore
    FSWatch --> Orch
    AppScan --> Orch
    Scanner --> SQLite
    Parser --> SQLite
    SearchEngine --> SQLite

    Orch -. "비텍스트 문서 변경 시에만" .-> Kordoc
    Orch -. "자연어 검색 / 배치 카드화 시에만" .-> Claude
    Orch -. "자연어 검색 / 배치 카드화 시에만" .-> Codex
```

### 1.1 언어 역할 분담 원칙 (Swift vs Rust)
성능·메모리·이식성이 중요한 코어는 **Rust 정적 라이브러리(`libbbama_core.a`)**로, macOS 시스템 API·UI는 **Swift 6**로 명확히 분리합니다. 별도 Rust 데몬 프로세스를 띄우지 않고 Swift 바이너리에 정적 링크하므로 **단일 프로세스, IPC 0ms, 메모리 오버헤드 0**을 유지합니다.

| 영역 | 담당 | 이유 |
| :--- | :--- | :--- |
| **디렉토리 고속 스캔 + 제외 필터 + `BLAKE3` 해싱** | **Rust** | 홈 디렉토리 전체 재스캔 및 내용 변경 판별을 수십 ms 내로 처리 (`BLAKE3`는 SHA256 대비 수 배 빠름) |
| **SQLite(FTS5 + 경량 그래프) 스토리지 & 쿼리** | **Rust** | `rusqlite`(bundled 최신 SQLite + FTS5 내장)로 단일 진실 공급원 관리, `cargo test`로 UI 없이 초고속 단위 테스트 가능 |
| **한글 초성/자모 분해 & 퍼지 매칭 / 계산기** | **Rust** | 키스트로크당 `<1ms` 지연 없는 매칭 (앱·파일명·폴더명 통합 스코어링) |
| **`.md`/`.txt`/`.csv` 파싱 & 마크다운 섹션 분할** | **Rust** | 외부 프로세스 호출 없이 1ms 미만으로 직접 파싱·청킹 |
| **AI 자연어 검색용 초압축 후보 카탈로그 생성** | **Rust** | FTS5 + 그래프 + 카탈로그 보강 조합 및 토큰 예산 내 문자열 직렬화 |
| **macOS UI & 시스템 통합** | **Swift** | `NSPanel`, `MenuBarExtra`, `Settings`, `Carbon` 글로벌 단축키, `QLPreviewPanel`, `FSEvents`, `NSWorkspace`, `SMAppService` |
| **외부 프로세스 수명주기 관리 (`kordoc`, `claude`, `codex`)** | **Swift** | UI 취소(`Esc`) / `Task` 취소와 직결된 `Process` 실행 및 즉시 종료(`SIGTERM`) |

### 1.2 Zero-Idle & CPU 스파이크 방지
- `kordoc` 워커와 AI CLI(`claude`, `codex`)는 **상주시키지 않고** 필요 시에만 실행 후 즉시 종료한다.
- 여러 파일이 동시에 변경되면 디바운스 창(3초) 동안 모인 파일 목록(최대 20개)을 **단 1회의 `bun kordoc-worker.mjs` 호출**로 일괄 파싱하고 프로세스를 내려 콜드스타트와 CPU 점유를 최소화한다. (`qualityOfService = .utility`, 효율 코어 우선 배정)

---

## 2. 프로젝트 디렉토리 및 모듈 구조

```text
bbama/
├── docs/
│   ├── PRD.md
│   └── ARCHITECTURE.md
├── core/                         # Rust 정적 라이브러리 (bbama-core)
│   ├── Cargo.toml                # crate-type = ["staticlib", "rlib"]
│   ├── include/
│   │   └── bbama_core.h          # 얇은 C ABI 헤더 (Swift CInterop 브리지)
│   └── src/
│       ├── lib.rs                # C-FFI 엔트리포인트 (~10개) + 메모리 해제 함수
│       ├── db/
│       │   ├── mod.rs            # SQLite 초기화 (WAL, FTS5, 마이그레이션)
│       │   ├── documents.rs      # 문서와 기억 카드 관리, 검색 색인 갱신
│       │   ├── storage.rs        # 섹션 압축, 스키마 이전, 공간 회수
│       │   ├── pairs.rs          # 두 글자 검색용 색인
│       │   └── graph.rs          # graph_nodes, graph_edges, 이웃 탐색
│       ├── scanner/
│       │   ├── filter.rs         # 시스템/클라우드/개발 폴더 제외 + 확장자 필터
│       │   └── walker.rs         # 고속 병렬 스캔 + BLAKE3 해시 diff
│       ├── parser/
│       │   └── markdown.rs       # .md/.txt/.csv 네이티브 파싱 & 헤딩 섹션 분할
│       ├── search/
│       │   ├── hangul.rs         # 한글 자모/초성 분해 & 퍼지 스코어링
│       │   ├── calculator.rs     # 사칙연산·괄호·퍼센트 수식 평가기
│       │   ├── instant.rs        # 앱 + 계산기 + FTS5 + 2글자 보완 통합 즉시 검색
│       │   └── catalog.rs        # 자연어 검색용 후보 수집(FTS5+Graph+보강) & 압축
│       └── models.rs             # FFI 입출력 serde DTO
├── Package.swift                 # Swift 6 macOS 14+ 타겟 + CBbamaCore 정적 링크
├── Sources/
│   ├── CBbamaCore/               # C 헤더 modulemap 래퍼
│   │   └── module.modulemap
│   └── bbama/
│       ├── App/
│       │   ├── BbamaApp.swift            # @main, MenuBarExtra, Settings, AppDelegate
│       │   ├── AppState.swift            # 전역 상태(인덱스 통계, 설정, 현재 작업)
│       │   └── SettingsStore.swift       # 설정 영속화
│       ├── Bridge/
│       │   └── CoreBridge.swift          # CBbamaCore Swift 래퍼 (Codable ↔ JSON C-FFI)
│       ├── Launcher/
│       │   ├── LauncherPanel.swift       # NSPanel (nonactivatingPanel, floating)
│       │   ├── LauncherView.swift        # 검색창, 결과 리스트, 브레드크럼, 1줄 근거
│       │   ├── HotkeyManager.swift       # Carbon RegisterEventHotKey 글로벌 단축키
│       │   ├── QuickLookController.swift # QLPreviewPanel 연동
│       │   └── AppBundleScanner.swift    # .app 목록·아이콘 수집 & 실행
│       ├── Indexing/
│       │   ├── FSEventsWatcher.swift     # macOS FSEvents 스트림 래퍼
│       │   ├── KordocRunner.swift        # bun kordoc-worker.mjs 온디맨드 실행기
│       │   ├── MemoryCardBuilder.swift   # 15~20개 배치 AI 기억 카드 & 그래프 생성
│       │   └── IndexingCoordinator.swift # 디바운스, 증분 업데이트 오케스트레이터
│       ├── Search/
│       │   └── SearchOrchestrator.swift  # Instant(Rust) + AI(CLI) 2-Tier 검색 조율
│       └── AI/
│           ├── AIProvider.swift          # 프로토콜 + 공통 입출력 Codable 모델
│           ├── ClaudeCLIProvider.swift   # claude -p 어댑터
│           └── CodexCLIProvider.swift    # codex exec 어댑터
├── scripts/
│   └── build-core.sh             # cargo build --release -> libbbama_core.a 빌드 스크립트
└── workers/
    └── kordoc/
        ├── package.json                  # 의존성: "kordoc"
        └── kordoc-worker.mjs             # stdin JSON 파일목록 -> stdout NDJSON 파싱 결과
```

---

## 3. Swift ↔ Rust C-FFI 경계 설계 (`bbama_core.h`)

FFI 복잡도와 빌드 오버헤드를 최소화하기 위해 **얇은 핸들 + JSON 페이로드 C ABI**를 사용합니다. (호출당 수 마이크로초 수준, 외부 코드젠 도구 불필요)

```c
typedef struct BbamaCore BbamaCore;

// 수명주기
BbamaCore* bbama_open(const char* db_path);
void       bbama_close(BbamaCore* core);
void       bbama_free_string(char* ptr);

// 스캔 & 인덱싱
char* bbama_scan_diff(BbamaCore* core, const char* root_path, const char* config_json);
char* bbama_index_native_file(BbamaCore* core, const char* file_path, const char* home_path);
char* bbama_upsert_parsed_doc(BbamaCore* core, const char* parsed_doc_json);
char* bbama_delete_document(BbamaCore* core, const char* file_path);

// AI 기억 카드 & 그래프
char* bbama_get_pending_card_batch(BbamaCore* core, int32_t limit);
char* bbama_save_memory_cards(BbamaCore* core, const char* cards_json);

// 검색 & 캐시 & 통계
char* bbama_instant_search(BbamaCore* core, const char* req_json);
char* bbama_lookup_ai_cache(BbamaCore* core, const char* query, const char* provider, const char* model);
char* bbama_store_ai_cache(BbamaCore* core, const char* cache_entry_json);
char* bbama_collect_ai_candidates(BbamaCore* core, const char* query, int32_t max_candidates);
char* bbama_record_open(BbamaCore* core, int64_t doc_id);
char* bbama_get_stats(BbamaCore* core);
char* bbama_maintain_index(BbamaCore* core, int32_t force);
```

- 모든 반환 문자열은 `{ "ok": true, "data": ... }` 또는 `{ "ok": false, "error": "..." }` 형식의 UTF-8 JSON이며, Swift `CoreBridge`가 `defer { bbama_free_string(ptr) }`로 안전하게 해제한다.
- Rust `BbamaCore` 내부는 `Mutex<Connection>`(또는 읽기 풀 + 쓰기 1개)로 스레드 안전성을 보장하며, Swift에서는 `actor CoreBridge`로 감싸 Swift 6 strict concurrency를 깔끔하게 만족한다.

---

## 4. SQLite 단일 파일 데이터 스키마

DB 파일 경로: `~/Library/Application Support/bbama/index.db`
초기 프라그마: `PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA foreign_keys = ON; PRAGMA temp_store = MEMORY;`

```sql
-- 1. 문서 마스터 테이블
CREATE TABLE documents (
    id              INTEGER PRIMARY KEY AUTOINCREMENT,
    path            TEXT NOT NULL UNIQUE,         -- 절대 경로
    filename        TEXT NOT NULL,                -- 확장자 포함 파일명
    folder_path     TEXT NOT NULL,                -- 홈 기준 상대 폴더 경로 (예: Documents/2025_사업/견적)
    ext             TEXT NOT NULL,                -- 소문자 확장자 (hwp, hwpx, pdf, md ...)
    file_size       INTEGER NOT NULL,
    mtime           REAL NOT NULL,                -- Unix timestamp
    content_hash    TEXT NOT NULL,                -- BLAKE3 hex (파일 내용 변경 감지용)
    title           TEXT,                         -- 문서 내부 제목(메타데이터 또는 첫 헤딩)
    toc_text        TEXT,                         -- 목차 헤딩 모음 ("1. 개요 > 2. 예산안 > ...")
    preview_text    TEXT,                         -- 앞부분 800자 발췌 (AI 카드화·스니펫용)
    has_tables      INTEGER NOT NULL DEFAULT 0,   -- 표 포함 여부 (0/1)
    parse_status    TEXT NOT NULL DEFAULT 'ok',   -- ok | failed | skipped
    parse_error     TEXT,
    open_count      INTEGER NOT NULL DEFAULT 0,   -- 사용자 오픈 빈도 (Frecency)
    last_opened_at  REAL,
    indexed_at      REAL NOT NULL
);

CREATE INDEX idx_documents_folder ON documents(folder_path);
CREATE INDEX idx_documents_ext ON documents(ext);
CREATE INDEX idx_documents_mtime ON documents(mtime DESC);

-- 2. 문서별 섹션 목록이 같으면 압축본 하나를 공유
CREATE TABLE section_sets (
    id              INTEGER PRIMARY KEY AUTOINCREMENT,
    digest          BLOB NOT NULL UNIQUE,         -- 압축 전 JSON의 BLAKE3
    payload         BLOB NOT NULL                 -- [순서, 제목 경로, 본문, 표 여부] 목록을 zlib 압축
);
CREATE TABLE document_sections (
    doc_id          INTEGER PRIMARY KEY REFERENCES documents(id) ON DELETE CASCADE,
    is_ocr          INTEGER NOT NULL,             -- OCR 문서는 로컬 검색만 허용
    set_id          INTEGER NOT NULL REFERENCES section_sets(id)
);
CREATE INDEX idx_section_references ON document_sections(set_id);

-- 3. AI 기억 카드 테이블 (2단계 배치 생성)
CREATE TABLE memory_cards (
    doc_id            INTEGER PRIMARY KEY REFERENCES documents(id) ON DELETE CASCADE,
    content_hash      TEXT NOT NULL,              -- 생성 당시 BLAKE3 해시 (변경 시 재생성 판단)
    one_line_summary  TEXT NOT NULL,              -- 일상어 기반 1줄 요약
    colloquial_tags   TEXT NOT NULL,              -- 쉼표/공백 구분 연상 키워드·별칭
    doc_type          TEXT NOT NULL DEFAULT '',   -- 예: 견적서, 회의록, 보고서, 계약서, 기획안
    period_hint       TEXT NOT NULL DEFAULT '',   -- 문서 내 언급된 시기 (예: 2025-H2, 2024-03)
    provider          TEXT NOT NULL,              -- claude | codex
    generated_at      REAL NOT NULL
);

-- 4. 경량 로컬 지식 그래프 (SQLite 기반, 별도 GraphDB 불필요)
CREATE TABLE graph_nodes (
    id              INTEGER PRIMARY KEY AUTOINCREMENT,
    kind            TEXT NOT NULL,                -- person | org | project | topic | folder
    name            TEXT NOT NULL,                -- 정규화된 이름
    UNIQUE(kind, name)
);

CREATE TABLE graph_edges (
    doc_id          INTEGER NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
    node_id         INTEGER NOT NULL REFERENCES graph_nodes(id) ON DELETE CASCADE,
    relation        TEXT NOT NULL,                -- in_folder | mentions | about | authored_by
    weight          REAL NOT NULL DEFAULT 1.0,
    PRIMARY KEY (doc_id, node_id, relation)
);

CREATE INDEX idx_graph_edges_node ON graph_edges(node_id);

-- 5. FTS5 전문 검색 인덱스 (문서 단위 통합 + 가중치 검색)
-- rowid = documents.id. 원문은 section_sets에서 복원
CREATE VIRTUAL TABLE docs_fts USING fts5(
    filename, folder_path, toc_text, one_line_summary,
    colloquial_tags, entities_text, body_text,
    tokenize='trigram', content='', contentless_delete=1
);
-- metadata_pairs의 rowid는 documents.id, body_pairs의 rowid는 section_sets.id
CREATE VIRTUAL TABLE metadata_pairs USING fts5(
    terms, tokenize='ascii', detail=none, content='', contentless_delete=1
);
CREATE VIRTUAL TABLE body_pairs USING fts5(
    terms, tokenize='ascii', detail=none, content='', contentless_delete=1
);
CREATE VIRTUAL TABLE pair_vocab USING fts5vocab(body_pairs, 'instance');

-- 6. 앱 메타 & 카탈로그 버전 (캐시 자동 무효화용)
CREATE TABLE app_meta (
    key             TEXT PRIMARY KEY,
    value           TEXT NOT NULL
);
-- 예: ('catalog_version', '42') -> 문서/기억카드 변경 시 +1 증가

-- 7. 로컬 AI 자연어 검색 캐시 (LRU 최대 500건)
CREATE TABLE ai_search_cache (
    cache_key       TEXT PRIMARY KEY,             -- BLAKE3(norm_query | provider | model | catalog_version)
    norm_query      TEXT NOT NULL,
    provider        TEXT NOT NULL,
    model           TEXT NOT NULL,
    catalog_version INTEGER NOT NULL,
    response_json   TEXT NOT NULL,                -- AI 매칭 결과 JSON (doc_id, confidence, reason)
    hit_count       INTEGER NOT NULL DEFAULT 0,
    created_at      REAL NOT NULL,
    last_hit_at     REAL NOT NULL
);

CREATE INDEX idx_ai_cache_last_hit ON ai_search_cache(last_hit_at ASC);

-- 8. 콘텐츠 해시 기반 기억 카드 백업 캐시 (파일 이동/이름변경/복원 시 AI 재호출 방지)
CREATE TABLE card_hash_cache (
    content_hash      TEXT PRIMARY KEY,           -- BLAKE3 hex
    one_line_summary  TEXT NOT NULL,
    colloquial_tags   TEXT NOT NULL,
    doc_type          TEXT NOT NULL DEFAULT '',
    period_hint       TEXT NOT NULL DEFAULT '',
    entities_json     TEXT NOT NULL DEFAULT '[]',
    provider          TEXT NOT NULL,
    updated_at        REAL NOT NULL
);
```

### 4.1 한국어 검색 최적화 (Rust `search/instant.rs` & `hangul.rs`)
- **3글자 이상 토큰**: SQLite `docs_fts` (`trigram`)로 BM25 가중치 검색 (`"견적서"` → `"견적서를"`, `"2025_서버견적서"` 즉시 히트)
- **두 글자 검색**은 `metadata_pairs`로 후보를 좁히고 `LIKE`로 확인한다. 독립된 두 글자 단어는 `pair_vocab`에서 본문 일치 여부와 빈도를 읽어 같은 섹션 목록을 공유하는 모든 문서를 찾는다.
- **한글 초성·자모 검색**은 파일명과 폴더명을 분해한 결과를 메모리에 보관한다. 카탈로그 버전이 바뀌면 다음 검색에서 갱신한다.

### 4.2 스키마 이전과 용량 관리

이전 앱을 종료하고 데이터 디렉터리를 백업한 뒤 업그레이드한다. 최초 실행 시 `storage.rs`가 기존 `sections`를 문서별로 압축하고 복원한 값을 대조한다. 섹션 수와 FTS 무결성 검사를 통과하면 기존 테이블 삭제와 `user_version=2` 변경을 한 트랜잭션으로 확정한다. 실패하면 이전 작업을 롤백한다. 구버전으로 돌아갈 때는 앱을 종료하고 업그레이드 전 백업을 복원한다.

마지막 참조를 삭제하면 트리거가 해당 압축본과 두 글자 본문 색인을 삭제한다. 앱은 초기화와 색인 갱신 후 30초 뒤에 정리를 시도하며 스캔이나 카드 생성 중이면 연기한다. 색인 변경이 256건 이상이면 FTS를 병합하고, 빈 페이지가 16 MiB 이상이면서 전체의 20% 이상이면 `VACUUM`을 실행한다. **설정 → 상태 · 캐시 → DB 최적화**는 두 작업을 모두 실행한다.

---

## 5. `kordoc` 온디맨드 워커 계약

### 5.1 실행 방식
- Swift의 `KordocRunner`가 `bun run workers/kordoc/kordoc-worker.mjs`를 `Process`로 실행한다.
- **입력 (`stdin`, JSON)**:
  ```json
  {
    "files": [
      "/Users/sangyi/Documents/2025/견적서.hwpx",
      "/Users/sangyi/Documents/2025/보고서.pdf"
    ],
    "maxChars": 40000
  }
  ```
- **출력 (`stdout`, 파일당 1줄 NDJSON)**:
  ```json
  {
    "path": "/Users/sangyi/Documents/2025/견적서.hwpx",
    "success": true,
    "title": "서버 증설 견적서",
    "toc": ["1. 개요", "2. 품목별 단가", "3. 납품 조건"],
    "hasTables": true,
    "preview": "# 서버 증설 견적서\n...",
    "sections": [
      { "headingPath": "1. 개요", "content": "...", "hasTable": false },
      { "headingPath": "2. 품목별 단가", "content": "| 품목 | 금액 |...", "hasTable": true }
    ]
  }
  ```
- 워커 내부에서는 `import { parse } from "kordoc"`를 사용해 각 파일을 파싱하고, 마크다운 헤딩(`#`, `##`, `###`) 기준으로 `sections`와 `toc`를 분리해 반환한다.
- 파싱 결과는 Swift가 그대로 `bbama_upsert_parsed_doc`으로 Rust 코어에 넘겨 SQLite 단일 트랜잭션으로 저장한다.

### 5.2 파일 감시 & 제외 필터 (Rust `scanner/filter.rs` 단일 기준)
- `FSEvents` 감시 루트: `~` (사용자 홈 디렉토리)
- 기본 자동 제외 규칙:
  - 숨김 경로(`.`으로 시작: `.git`, `.cache`, `.Trash` 등)
  - 시스템/클라우드: `Library` (`~/Library/Mobile Documents` iCloud, `~/Library/CloudStorage` Google Drive·OneDrive·Dropbox 전부 차단), `Google Drive`, `Dropbox`, `OneDrive`, `Applications`, `Movies`, `Music`, `Pictures`
  - 개발/빌드 캐시: `node_modules`, `build`, `dist`, `target`, `DerivedData`, `Pods`, `venv`, `__pycache__`, `vendor`
  - 사용자 설정 추가 제외 폴더
- 지원 확장자:
  - **Rust 직접 파싱**: `md`, `txt`, `csv`
  - **`kordoc` 온디맨드 파싱**: `hwp`, `hwpx`, `pdf`, `docx`, `xlsx`, `pptx`, `rtf`
- 변경 판별: `mtime` + `file_size` 1차 비교 → 다르면 Rust `BLAKE3` 해시 2차 비교 → 실제 내용 변경 시에만 파싱 실행.

---

## 6. AI CLI 어댑터 설계 (`Claude Code` & `Codex CLI`)

실제 로컬에 설치된 CLI 버전을 기준으로, **구독 OAuth를 유지하면서 최소 오버헤드·구조화 JSON 강제·세션 파일 미생성** 옵션을 정확히 적용합니다.

### 6.1 공통 프로토콜
```swift
protocol AIProvider: Sendable {
    var kind: AIProviderKind { get } // .claude | .codex
    func completeJSON<T: Decodable>(
        prompt: String,
        jsonSchema: String,
        model: String?,
        timeout: TimeInterval
    ) async throws -> T
}
```
- 긴 프롬프트는 인자 길이 제한(`ARG_MAX`)을 피하기 위해 항상 **`stdin` 파이프**로 전달한다.
- 실행 환경(`environment`): Swift GUI 앱은 셸 `PATH`를 상속받지 않으므로 `/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin`을 명시 주입한다.
- 취소 처리: `Esc` 또는 새 검색 시작 시 `Task` 취소 핸들러에서 `process.terminate()`를 호출해 좀비 프로세스를 방지한다.

### 6.2 Claude Code CLI 어댑터 (`ClaudeCLIProvider`)
```bash
/opt/homebrew/bin/claude -p \
  --output-format json \
  --json-schema '<JSON_SCHEMA>' \
  --tools "" \
  --no-session-persistence \
  --disable-slash-commands \
  --effort low \
  --model <model>
```
- **주의 (`--bare` 사용 금지)**: `--bare`는 키체인/OAuth를 건너뛰고 `ANTHROPIC_API_KEY`만 요구하므로 구독 연동에서는 사용하지 않는다.
- 작업 디렉토리는 빈 임시 디렉토리(`/tmp/bbama-ai-cwd`)로 지정해 주변 `CLAUDE.md` 자동 로딩을 차단한다.

### 6.3 GPT Codex CLI 어댑터 (`CodexCLIProvider`)
```bash
/opt/homebrew/bin/codex exec \
  --ephemeral \
  --skip-git-repo-check \
  --sandbox read-only \
  --output-schema /tmp/bbama-schema-<uuid>.json \
  --output-last-message /tmp/bbama-out-<uuid>.json \
  --model <model> \
  -
```
- `--ephemeral`: 세션 파일 미저장
- `--skip-git-repo-check`: 임시 디렉토리에서도 에러 없이 실행
- `--output-schema` + `--output-last-message`: 스키마가 검증된 최종 JSON 파일만 읽어 `Decodable` 디코딩 후 임시 파일 즉시 삭제

---

## 7. 벡터 없는(Vectorless) 자연어 검색 알고리즘

### Step 1. 로컬 캐시 우선 조회 (< 1ms) & Rust 후보 수집 (< 10ms)
1. **로컬 캐시 조회 (`bbama_lookup_ai_cache`)**:
   - 질문을 정규화(공백 정리, 말끝 불용어 `"뭐더라"`, `"어디있지"`, `"?"` 제거)한 뒤 현재 `catalog_version`과 조합해 `ai_search_cache`를 조회한다.
   - 히트 시 **AI CLI를 호출하지 않고 1ms 만에 결과를 즉시 반환**한다. (`⇧Tab` 입력 시 캐시 우회)
2. **후보 수집 (`bbama_collect_ai_candidates`)**:
   - **FTS5 + 2글자 보완 후보**: `docs_fts` BM25 가중치 검색 (`filename`, `one_line_summary`, `colloquial_tags`, `toc_text`, `body_text`)
   - **경량 그래프 이웃 후보**: `Q`에 등장한 인물/기관/프로젝트/폴더명이 `graph_nodes`와 매칭되면 `graph_edges`로 연결된 문서 추가
   - **안정 정렬(Stable Sort) 카탈로그 보강**:
     - 전체 문서가 **400개 이하**이면: 전체 문서의 초압축 카탈로그를 **`doc_id ASC` 고정 순서**로 직렬화해 Prompt Cache 접두사 일치를 극대화하고, FTS5/그래프 상위 후보 ID 목록은 프롬프트 맨 끝에 힌트로 첨부
     - 400개 초과이면: FTS5 + 그래프 상위 45개 + 최근 수정/열람 상위 15개를 `doc_id ASC`로 정렬해 전달

### Step 2. AI CLI 정밀 랭킹 & 근거 생성 (1.5~3.5초, 1회 호출)
후보 포맷(문서당 ~45~65 토큰):
```text
[12] 2025_견적_최종.hwpx | Documents/2025_사업/A사 | 2025-09-14 | 요약: A사 서버 증설 2차 견적서(표 포함) | 태그: 서버비용, 하드웨어, 납품, 견적 | 목차: 1.개요 > 2.품목별단가
```
- **AI 출력 JSON Schema**:
```json
{
  "type": "object",
  "properties": {
    "matches": {
      "type": "array",
      "maxItems": 5,
      "items": {
        "type": "object",
        "properties": {
          "doc_id": { "type": "integer" },
          "confidence": { "type": "number" },
          "reason": { "type": "string" }
        },
        "required": ["doc_id", "confidence", "reason"]
      }
    }
  },
  "required": ["matches"]
}
```
- 반환된 `doc_id` 목록은 즉시 `bbama_store_ai_cache`에 저장하고, 최상단 1~5위로 렌더링해 `reason`(1줄 근거) + `folder_path`(브레드크럼)를 표시한다.

---

## 8. AI 캐시 및 토큰 효율화 전략 (Claude / Codex 공통)

구독 사용량(Rate Limit) 절약과 응답 속도 단축을 위해 **서버 측 Prompt Caching**과 **로컬 SQLite 영속 캐시**의 2중 캐시 전략을 적용합니다.

### 8.1 서버 측 Prompt Caching (Prefix Cache 히트 극대화)
Claude와 OpenAI(Codex)는 프롬프트 **앞부분(Prefix)이 바이트 단위로 완전히 일치**할 때 Prompt Cache가 히트하여 토큰 소모와 첫 토큰 지연(TTFT)을 크게 줄여줍니다.

1. **프롬프트 3단 고정 레이아웃 (`[불변] → [준불변] → [동적]`)**:
   - **Block 1 (완전 불변)**: 시스템 역할 지시문, 한국어 문서 매칭 규칙, 출력 형식 안내 (절대 동적 값 삽입 금지)
   - **Block 2 (준불변, `doc_id ASC` 고정 정렬)**: 초압축 문서 카탈로그 스냅샷 + 기준 날짜는 초/분이 아닌 **`YYYY-MM-DD`(일 단위)**로만 표기 → 문서 변경이 없으면 **하루 종일 앞부분이 100% 바이트 동일하여 캐시 히트!**
   - **Block 3 (맨 끝, 동적)**: 사용자의 자연어 질문 `Q` + FTS5/그래프가 추출한 상위 힌트 `doc_id` 목록
2. **배치 기억 카드화 Prefix 재사용**:
   - 15개씩 여러 배치를 돌릴 때, 시스템 지시문 + Few-shot 예시(Block 1)를 바이트 단위로 100% 동일하게 유지해 2번째 배치부터 즉시 캐시 히트를 유도한다.
3. **컨텍스트 오염 차단**:
   - `claude`: 빈 작업 디렉토리 + `--tools "" --disable-slash-commands --no-session-persistence` (매번 달라지는 프로젝트 `CLAUDE.md`/Git 상태 유입 방지)
   - `codex`: 빈 작업 디렉토리 + `--ephemeral --skip-git-repo-check --ignore-user-config --ignore-rules` (로컬 설정/Git 컨텍스트 유입 방지)

### 8.2 로컬 SQLite 영속 캐시 (AI 호출 자체를 생략)
1. **검색 결과 캐시 (`ai_search_cache`)**:
   - 키: `(정규화 질문, provider, model, catalog_version)`
   - 문서·기억 카드가 바뀔 때만 `app_meta.catalog_version`이 `+1` 되며, 변경이 없는 동안 같은/유사한 질문 재검색은 **0토큰 · 1ms**로 즉시 응답
   - LRU 상한 500건 유지로 DB 크기 고정
2. **콘텐츠 해시 기억 카드 캐시 (`card_hash_cache`)**:
   - 파일을 다른 폴더로 이동하거나 이름만 바꾼 경우, 또는 `mtime`만 갱신된 경우: `BLAKE3` 해시가 일치하면 **AI 호출 없이 기존 기억 카드를 즉시 복원**하고 폴더 그래프 엣지만 로컬에서 갱신
3. **Singleflight & 즉시 취소**:
   - 동일 쿼리 연타 시 중복 CLI 실행 차단, 새 쿼리 입력 또는 `Esc` 시 진행 중인 CLI 프로세스를 즉시 `SIGTERM` 종료해 낭비되는 호출 차단

---

## 9. 배치 기억 카드 & 경량 그래프 생성 파이프라인

- 대상 조회: `bbama_get_pending_card_batch(core, 15)` (`memory_cards` 미생성 또는 `content_hash` 변경 문서)
- 배치 크기: **15개씩 묶어** AI CLI 1회 호출 (문서 300개 기준 총 20회 호출)
- AI 출력 JSON Schema:
  ```json
  {
    "type": "object",
    "properties": {
      "cards": {
        "type": "array",
        "items": {
          "type": "object",
          "properties": {
            "doc_id": { "type": "integer" },
            "one_line_summary": { "type": "string" },
            "colloquial_tags": { "type": "array", "items": { "type": "string" } },
            "doc_type": { "type": "string" },
            "period_hint": { "type": "string" },
            "entities": {
              "type": "array",
              "items": {
                "type": "object",
                "properties": {
                  "kind": { "type": "string", "enum": ["person", "org", "project", "topic"] },
                  "name": { "type": "string" }
                },
                "required": ["kind", "name"]
              }
            }
          },
          "required": ["doc_id", "one_line_summary", "colloquial_tags", "doc_type", "period_hint", "entities"]
        }
      }
    },
    "required": ["cards"]
  }
  ```
- 저장: `bbama_save_memory_cards`가 단일 SQLite 트랜잭션으로 `memory_cards` 업서트 + `graph_nodes`/`graph_edges` 갱신(폴더 경로 컴포넌트도 `kind = 'folder'` 노드로 자동 연결) + `docs_fts` 재색인을 처리한다.

---

## 10. macOS 권한 및 빌드 구성

1. **파일 접근 권한 (TCC)**: App Sandbox를 비활성화한 로컬 빌드 앱으로 구성해 홈 폴더 스캔 및 로컬 CLI(`bun`, `claude`, `codex`) 실행을 제한 없이 지원하며, 설정 창에 Full Disk Access 안내를 제공한다.
2. **글로벌 단축키**: `Carbon` `RegisterEventHotKey` 사용(손쉬운 사용 권한 불필요). `⌘Space` 사용 시 macOS Spotlight 단축키만 해제하면 충돌 없이 대체 가능.
3. **런처 윈도우 (`NSPanel`)**: `[.borderless, .nonactivatingPanel]`, `level = .floating`, `collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]`.
4. **빌드 파이프라인**: `scripts/build-core.sh`로 `core/`를 `release` 정적 라이브러리(`libbbama_core.a`, arm64)로 빌드 → `Package.swift`의 `linkerSettings`로 Swift 앱에 정적 링크하여 단일 `.app` 번들 생성.

---

## 11. 구현 착수 순서

1. **Step 1**: Rust `core/` (`bbama-core`) 스캐폴딩 — SQLite 스키마(`rusqlite`), `PathFilter` + `BLAKE3` 스캐너, `.md`/`.txt` 파서, 한글 초성/퍼지 엔진, 계산기, FTS5+그래프 검색 + `cargo test` 검증
2. **Step 2**: `workers/kordoc` 초기화 및 실제 `hwp/hwpx/pdf/docx/xlsx` 파싱 동작 검증
3. **Step 3**: Swift `CBbamaCore` 정적 링크 브리지 + 메뉴바 앱(`MenuBarExtra`) + `LauncherPanel` + `HotkeyManager` + `Quick Look` + `FSEvents` + `KordocRunner` 연결 (Milestone 1 완성!)
4. **Step 4**: `ClaudeCLIProvider` & `CodexCLIProvider` 구현 + 실제 CLI 호출 테스트
5. **Step 5**: `MemoryCardBuilder`(배치 기억 카드·그래프) + 자연어 검색 2-Tier UX + `SettingsView` 4개 탭 완성
