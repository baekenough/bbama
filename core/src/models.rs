use serde::{Deserialize, Serialize};

#[derive(Debug, Serialize)]
pub struct FfiResponse<T: Serialize> {
    pub ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub data: Option<T>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

impl<T: Serialize> FfiResponse<T> {
    pub fn ok(data: T) -> Self {
        Self {
            ok: true,
            data: Some(data),
            error: None,
        }
    }

    pub fn err(msg: impl Into<String>) -> Self {
        Self {
            ok: false,
            data: None,
            error: Some(msg.into()),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ScanConfig {
    #[serde(default)]
    pub extra_excluded_dirs: Vec<String>,
    /// Extra scan roots in addition to the primary root (e.g. ~/OneDrive, which is a symlink into
    /// ~/Library/CloudStorage and is therefore never reached from the home walk).
    #[serde(default)]
    pub extra_included_dirs: Vec<String>,
    /// Names from DEFAULT_EXCLUDED_DIR_NAMES that the user switched off.
    #[serde(default)]
    pub disabled_default_excludes: Vec<String>,
    #[serde(default)]
    pub allowed_extensions: Vec<String>,
    #[serde(default = "default_max_file_size")]
    pub max_file_size_bytes: u64,
}

fn default_max_file_size() -> u64 {
    50 * 1024 * 1024
}

impl Default for ScanConfig {
    fn default() -> Self {
        Self {
            extra_excluded_dirs: vec![],
            extra_included_dirs: vec![],
            disabled_default_excludes: vec![],
            allowed_extensions: vec![],
            max_file_size_bytes: default_max_file_size(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ScanDiffResult {
    pub native_files: Vec<String>,
    pub kordoc_files: Vec<String>,
    pub deleted_paths: Vec<String>,
    /// Cloud "online-only" (dataless) files: index by name/path only, never read their content.
    #[serde(default)]
    pub placeholder_files: Vec<String>,
    pub unchanged_count: usize,
    pub scanned_total: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SectionInput {
    pub heading_path: String,
    pub content: String,
    #[serde(default)]
    pub has_table: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ParsedDocInput {
    pub path: String,
    pub home_path: String,
    pub title: Option<String>,
    #[serde(default)]
    pub toc: Vec<String>,
    #[serde(default)]
    pub has_tables: bool,
    #[serde(default)]
    pub preview: String,
    #[serde(default)]
    pub sections: Vec<SectionInput>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ParseFailureInput {
    pub path: String,
    pub home_path: String,
    pub error: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UpsertResult {
    pub doc_id: i64,
    pub card_reused_from_hash: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PendingCardDoc {
    pub doc_id: i64,
    pub filename: String,
    pub folder_path: String,
    pub ext: String,
    pub mtime_date: String,
    pub toc_text: String,
    pub preview_text: String,
    pub content_hash: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EntityInput {
    pub kind: String,
    pub name: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MemoryCardInput {
    pub doc_id: i64,
    pub one_line_summary: String,
    pub colloquial_tags: Vec<String>,
    #[serde(default)]
    pub doc_type: String,
    #[serde(default)]
    pub period_hint: String,
    #[serde(default)]
    pub entities: Vec<EntityInput>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SaveMemoryCardsRequest {
    pub provider: String,
    pub cards: Vec<MemoryCardInput>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AppEntryInput {
    pub name: String,
    pub localized_name: Option<String>,
    pub path: String,
    #[serde(default)]
    pub bundle_id: String,
    #[serde(default)]
    pub launch_count: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct InstantSearchRequest {
    pub query: String,
    /// Local UTC offset in seconds for calendar date filters (`오늘`, `이번달`). Absent = UTC.
    #[serde(default)]
    pub utc_offset_secs: Option<i64>,
    #[serde(default)]
    pub apps: Vec<AppEntryInput>,
    #[serde(default = "default_instant_limit")]
    pub limit: usize,
    #[serde(default = "default_include_folders")]
    pub include_folders: bool,
}

fn default_include_folders() -> bool {
    true
}

fn default_instant_limit() -> usize {
    12
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum InstantItem {
    Calculator {
        expression: String,
        result: String,
        score: f64,
    },
    /// Calculator-like helper row with its own look in the launcher (`tool`: "hangul_typo",
    /// "unit_convert", ...). Enter copies `result`; unknown `tool` values show as calculator rows.
    Tool {
        tool: String,
        expression: String,
        result: String,
        score: f64,
    },
    App {
        name: String,
        display_name: String,
        path: String,
        bundle_id: String,
        score: f64,
    },
    /// A folder that holds indexed documents (directly or in subfolders).
    Folder {
        /// Absolute path on disk (as stored by the scanner, so it opens as-is).
        path: String,
        /// Folder name, Hangul NFC-normalized.
        name: String,
        /// Parent folder relative to the home folder (`~` for the home folder itself).
        parent_path: String,
        /// Number of indexed documents inside, including subfolders.
        doc_count: i64,
        score: f64,
    },
    Document {
        doc_id: i64,
        path: String,
        filename: String,
        folder_path: String,
        ext: String,
        mtime: f64,
        summary: Option<String>,
        snippet: Option<String>,
        score: f64,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct InstantSearchResponse {
    pub items: Vec<InstantItem>,
    /// Active launcher filters (type / date / folder), omitted when none.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub filters: Vec<crate::search::filters::FilterChip>,
    pub suggest_ai: bool,
    pub elapsed_ms: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AiMatchEntry {
    pub doc_id: i64,
    pub confidence: f64,
    pub reason: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AiCacheStoreRequest {
    pub query: String,
    pub provider: String,
    pub model: String,
    pub matches: Vec<AiMatchEntry>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AiCacheLookupResponse {
    pub hit: bool,
    pub catalog_version: i64,
    pub matches: Vec<AiMatchEntry>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AiCandidatesResponse {
    pub catalog_version: i64,
    pub total_docs: i64,
    pub is_full_catalog: bool,
    pub today_date: String,
    pub stable_catalog_text: String,
    pub fts_hint_doc_ids: Vec<i64>,
    pub graph_hint_doc_ids: Vec<i64>,
    pub candidate_ids: Vec<i64>,
    pub candidate_count: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DocumentSummaryDto {
    pub doc_id: i64,
    pub path: String,
    pub filename: String,
    pub folder_path: String,
    pub ext: String,
    pub mtime: f64,
    pub one_line_summary: Option<String>,
    pub toc_text: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CoreStats {
    pub total_documents: i64,
    pub ok_documents: i64,
    pub failed_documents: i64,
    pub memory_card_count: i64,
    pub pending_card_count: i64,
    pub graph_node_count: i64,
    pub graph_edge_count: i64,
    pub catalog_version: i64,
    pub ai_cache_entries: i64,
    pub ai_cache_total_hits: i64,
    pub hash_card_reuses: i64,
    pub db_size_bytes: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FailedDocumentDto {
    pub path: String,
    pub filename: String,
    pub folder_path: String,
    pub error: String,
    pub indexed_at: f64,
}

/// One extracted section of a document, for the in-launcher text preview.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct DocumentTextSection {
    pub heading: String,
    pub content: String,
}

/// Stored text of one indexed document (used by the ⌘Y text preview for formats
/// Quick Look cannot render, such as HWP/HWPX).
#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct DocumentTextDto {
    /// False when no document with the requested id is in the index.
    pub found: bool,
    pub doc_id: i64,
    pub path: String,
    pub filename: String,
    pub folder_path: String,
    pub ext: String,
    pub mtime: f64,
    pub mtime_date: String,
    pub toc_text: String,
    /// "ok" or "failed".
    pub parse_status: String,
    pub parse_error: Option<String>,
    pub sections: Vec<DocumentTextSection>,
    /// Characters returned in `sections` (headings + contents).
    pub returned_chars: usize,
    /// Characters stored for the whole document.
    pub total_chars: usize,
    /// True when `sections` was cut at `max_chars`.
    pub truncated: bool,
}
