pub mod db;
pub mod models;
pub mod parser;
pub mod scanner;
pub mod search;

use std::ffi::{CStr, CString, c_char};
use std::path::Path;
use std::sync::Mutex;

use db::Database;
use models::{
    AiCacheStoreRequest, FfiResponse, InstantSearchRequest, ParseFailureInput, ParsedDocInput,
    SaveMemoryCardsRequest, ScanConfig,
};

pub struct BbamaCore {
    read_db: Mutex<Database>,
    write_db: Mutex<Database>,
}

impl BbamaCore {
    pub fn open(path: impl AsRef<Path>) -> db::DbResult<Self> {
        let write_db = Database::open(&path)?;
        let read_db = Database::open(&path)?;
        Ok(Self {
            read_db: Mutex::new(read_db),
            write_db: Mutex::new(write_db),
        })
    }
}

fn cstr_to_str<'a>(ptr: *const c_char) -> Result<&'a str, String> {
    if ptr.is_null() {
        return Err("null pointer argument".to_string());
    }
    unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .map_err(|e| format!("invalid utf-8: {}", e))
}

fn to_c_json<T: serde::Serialize>(res: Result<T, String>) -> *mut c_char {
    let payload = match res {
        Ok(data) => serde_json::to_string(&FfiResponse::ok(data))
            .unwrap_or_else(|e| format!(r#"{{"ok":false,"error":"serialize error: {}"}}"#, e)),
        Err(err) => serde_json::to_string(&FfiResponse::<serde_json::Value>::err(err))
            .unwrap_or_else(|_| r#"{"ok":false,"error":"unknown error"}"#.to_string()),
    };
    CString::new(payload)
        .unwrap_or_else(|_| CString::new(r#"{"ok":false,"error":"nul byte in json"}"#).unwrap())
        .into_raw()
}

fn with_read_db<T, F>(core: *mut BbamaCore, f: F) -> *mut c_char
where
    T: serde::Serialize,
    F: FnOnce(&Database) -> Result<T, String>,
{
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if core.is_null() {
            return Err("null BbamaCore handle".to_string());
        }
        let core_ref = unsafe { &*core };
        let guard = core_ref
            .read_db
            .lock()
            .map_err(|_| "read_db mutex poisoned".to_string())?;
        f(&guard)
    }));

    match result {
        Ok(inner) => to_c_json(inner),
        Err(_) => to_c_json::<serde_json::Value>(Err("panic in bbama-core".to_string())),
    }
}

fn with_write_db<T, F>(core: *mut BbamaCore, f: F) -> *mut c_char
where
    T: serde::Serialize,
    F: FnOnce(&mut Database) -> Result<T, String>,
{
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if core.is_null() {
            return Err("null BbamaCore handle".to_string());
        }
        let core_ref = unsafe { &*core };
        let mut guard = core_ref
            .write_db
            .lock()
            .map_err(|_| "write_db mutex poisoned".to_string())?;
        f(&mut guard)
    }));

    match result {
        Ok(inner) => to_c_json(inner),
        Err(_) => to_c_json::<serde_json::Value>(Err("panic in bbama-core".to_string())),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn bbama_parse_amount(amount: *const c_char) -> i64 {
    cstr_to_str(amount)
        .ok()
        .and_then(search::money::parse_amount)
        .and_then(|n| i64::try_from(n).ok())
        .unwrap_or(-1)
}

#[test]
fn currency_and_calculator_share_korean_units() {
    assert_eq!(bbama_parse_amount(c"1억2천".as_ptr()), 120_000_000);
    assert_eq!(bbama_parse_amount(c"1억2천만".as_ptr()), 120_000_000);
    assert_eq!(bbama_parse_amount(c"12만5천".as_ptr()), 125_000);
    assert_eq!(bbama_parse_amount(c"1만2억".as_ptr()), -1);
}

#[unsafe(no_mangle)]
pub extern "C" fn bbama_open(db_path: *const c_char) -> *mut BbamaCore {
    let res = std::panic::catch_unwind(|| {
        let path_str = cstr_to_str(db_path).ok()?;
        let core = BbamaCore::open(path_str).ok()?;
        Some(Box::into_raw(Box::new(core)))
    });
    match res {
        Ok(Some(ptr)) => ptr,
        _ => std::ptr::null_mut(),
    }
}

/// # Safety
/// A non-null handle must come from bbama_open, be closed exactly once,
/// and have no calls in progress or pending when it is closed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bbama_close(core: *mut BbamaCore) {
    if !core.is_null() {
        let _ = std::panic::catch_unwind(|| unsafe {
            drop(Box::from_raw(core));
        });
    }
}

/// # Safety
/// Pass null or an unmodified, owned response returned by this library, once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bbama_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        let _ = std::panic::catch_unwind(|| unsafe {
            drop(CString::from_raw(ptr));
        });
    }
}

/// # Safety
/// The handle from bbama_open must remain live throughout this call.
/// Non-null strings must be readable and NUL-terminated for the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bbama_scan_diff(
    core: *mut BbamaCore,
    root_path: *const c_char,
    config_json: *const c_char,
) -> *mut c_char {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if core.is_null() {
            return Err("null BbamaCore handle".to_string());
        }
        let root = cstr_to_str(root_path)?;
        let cfg: ScanConfig = if config_json.is_null() {
            ScanConfig::default()
        } else {
            let s = cstr_to_str(config_json)?;
            if s.trim().is_empty() {
                ScanConfig::default()
            } else {
                serde_json::from_str(s).map_err(|e| e.to_string())?
            }
        };
        let core_ref = unsafe { &*core };
        // Hold read_db lock ONLY for <1ms to snapshot existing metadata, then walk filesystem completely lock-free!
        let existing = {
            let guard = core_ref
                .read_db
                .lock()
                .map_err(|_| "read_db mutex poisoned".to_string())?;
            scanner::walker::load_existing_metadata(&guard).map_err(|e| e.to_string())?
        };
        Ok(scanner::walker::scan_diff_lockfree(
            &existing,
            Path::new(root),
            &cfg,
        ))
    }));
    match result {
        Ok(inner) => to_c_json(inner),
        Err(_) => to_c_json::<serde_json::Value>(Err("panic in bbama_scan_diff".to_string())),
    }
}

/// # Safety
/// The handle from bbama_open must remain live throughout this call.
/// Both paths must be readable and NUL-terminated for the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bbama_index_native_file(
    core: *mut BbamaCore,
    file_path: *const c_char,
    home_path: *const c_char,
) -> *mut c_char {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if core.is_null() {
            return Err("null BbamaCore handle".to_string());
        }
        let fpath = cstr_to_str(file_path)?;
        let hpath = cstr_to_str(home_path)?;
        // Parse file on disk BEFORE acquiring write_db lock
        let parsed = parser::markdown::parse_native_file(Path::new(fpath), Path::new(hpath))
            .map_err(|e| e.to_string())?;
        let core_ref = unsafe { &*core };
        let mut guard = core_ref
            .write_db
            .lock()
            .map_err(|_| "write_db mutex poisoned".to_string())?;
        guard
            .upsert_parsed_document(&parsed)
            .map_err(|e| e.to_string())
    }));
    match result {
        Ok(inner) => to_c_json(inner),
        Err(_) => to_c_json::<serde_json::Value>(Err("panic in bbama_index_native_file".to_string())),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn bbama_upsert_parsed_doc(
    core: *mut BbamaCore,
    parsed_doc_json: *const c_char,
) -> *mut c_char {
    with_write_db(core, |db| {
        let s = cstr_to_str(parsed_doc_json)?;
        let input: ParsedDocInput = serde_json::from_str(s).map_err(|e| e.to_string())?;
        db.upsert_parsed_document(&input).map_err(|e| e.to_string())
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn bbama_mark_parse_failed(
    core: *mut BbamaCore,
    fail_json: *const c_char,
) -> *mut c_char {
    with_write_db(core, |db| {
        let s = cstr_to_str(fail_json)?;
        let input: ParseFailureInput = serde_json::from_str(s).map_err(|e| e.to_string())?;
        db.mark_parse_failed(&input).map_err(|e| e.to_string())?;
        Ok(true)
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn bbama_delete_document(
    core: *mut BbamaCore,
    file_path: *const c_char,
) -> *mut c_char {
    with_write_db(core, |db| {
        let p = cstr_to_str(file_path)?;
        db.delete_document(p).map_err(|e| e.to_string())
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn bbama_get_pending_card_batch(
    core: *mut BbamaCore,
    limit: i32,
    excluded_dirs_json: *const c_char,
) -> *mut c_char {
    with_read_db(core, |db| {
        let excluded = parse_excluded_dirs(excluded_dirs_json)?;
        db.get_pending_card_batch(limit, &excluded).map_err(|e| e.to_string())
    })
}

/// `excluded_dirs_json` is a JSON array of absolute folder paths; NULL or empty means none.
fn parse_excluded_dirs(json: *const c_char) -> Result<Vec<String>, String> {
    if json.is_null() {
        return Ok(Vec::new());
    }
    let s = cstr_to_str(json)?;
    if s.trim().is_empty() {
        return Ok(Vec::new());
    }
    serde_json::from_str::<Vec<String>>(s).map_err(|e| e.to_string())
}

#[unsafe(no_mangle)]
pub extern "C" fn bbama_save_memory_cards(
    core: *mut BbamaCore,
    cards_json: *const c_char,
) -> *mut c_char {
    with_write_db(core, |db| {
        let s = cstr_to_str(cards_json)?;
        let req: SaveMemoryCardsRequest = serde_json::from_str(s).map_err(|e| e.to_string())?;
        db.save_memory_cards(&req).map_err(|e| e.to_string())
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn bbama_instant_search(
    core: *mut BbamaCore,
    req_json: *const c_char,
) -> *mut c_char {
    with_read_db(core, |db| {
        let s = cstr_to_str(req_json)?;
        let req: InstantSearchRequest = serde_json::from_str(s).map_err(|e| e.to_string())?;
        let collapse = search::dedupe::collapse_requested(s);
        search::dedupe::instant_search_collapsed(db, &req, collapse).map_err(|e| e.to_string())
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn bbama_lookup_ai_cache(
    core: *mut BbamaCore,
    query: *const c_char,
    provider: *const c_char,
    model: *const c_char,
) -> *mut c_char {
    with_write_db(core, |db| {
        let q = cstr_to_str(query)?;
        let p = cstr_to_str(provider)?;
        let m = cstr_to_str(model)?;
        search::catalog::lookup_ai_cache(db, q, p, m).map_err(|e| e.to_string())
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn bbama_store_ai_cache(
    core: *mut BbamaCore,
    entry_json: *const c_char,
) -> *mut c_char {
    with_write_db(core, |db| {
        let s = cstr_to_str(entry_json)?;
        let req: AiCacheStoreRequest = serde_json::from_str(s).map_err(|e| e.to_string())?;
        search::catalog::store_ai_cache(db, &req).map_err(|e| e.to_string())?;
        Ok(true)
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn bbama_clear_ai_cache(core: *mut BbamaCore) -> *mut c_char {
    with_write_db(core, |db| {
        search::catalog::clear_ai_cache(db).map_err(|e| e.to_string())?;
        Ok(true)
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn bbama_collect_ai_candidates(
    core: *mut BbamaCore,
    query: *const c_char,
    max_candidates: i32,
    excluded_dirs_json: *const c_char,
) -> *mut c_char {
    with_read_db(core, |db| {
        let q = cstr_to_str(query)?;
        let excluded = parse_excluded_dirs(excluded_dirs_json)?;
        search::catalog::collect_ai_candidates(db, q, max_candidates.max(10) as usize, &excluded)
            .map_err(|e| e.to_string())
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn bbama_get_documents_by_ids(
    core: *mut BbamaCore,
    ids_json: *const c_char,
) -> *mut c_char {
    with_read_db(core, |db| {
        let s = cstr_to_str(ids_json)?;
        let ids: Vec<i64> = serde_json::from_str(s).map_err(|e| e.to_string())?;
        db.get_documents_by_ids(&ids).map_err(|e| e.to_string())
    })
}

/// Hard ceiling for the text preview so a huge spreadsheet cannot produce a multi-MB JSON payload.
pub const DOCUMENT_TEXT_MAX_CHARS: usize = 300_000;

#[unsafe(no_mangle)]
pub extern "C" fn bbama_get_document_text(
    core: *mut BbamaCore,
    doc_id: i64,
    max_chars: i32,
) -> *mut c_char {
    with_read_db(core, |db| {
        let cap = if max_chars <= 0 {
            DOCUMENT_TEXT_MAX_CHARS
        } else {
            (max_chars as usize).min(DOCUMENT_TEXT_MAX_CHARS)
        };
        db.get_document_text(doc_id, cap).map_err(|e| e.to_string())
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn bbama_record_open(core: *mut BbamaCore, doc_id: i64) -> *mut c_char {
    with_write_db(core, |db| {
        db.record_open(doc_id).map_err(|e| e.to_string())?;
        Ok(true)
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn bbama_get_stats(core: *mut BbamaCore) -> *mut c_char {
    with_read_db(core, |db| db.get_stats().map_err(|e| e.to_string()))
}

#[unsafe(no_mangle)]
pub extern "C" fn bbama_get_failed_documents(core: *mut BbamaCore, limit: i32) -> *mut c_char {
    with_read_db(core, |db| {
        db.get_failed_documents(limit).map_err(|e| e.to_string())
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn bbama_maintain_index(core: *mut BbamaCore, force: i32) -> *mut c_char {
    with_write_db(core, |db| db.maintain(force != 0).map_err(|e| e.to_string()))
}

#[unsafe(no_mangle)]
pub extern "C" fn bbama_reset_index(core: *mut BbamaCore) -> *mut c_char {
    with_write_db(core, |db| {
        db.reset_index().map_err(|e| e.to_string())?;
        Ok(true)
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::models::{
        AiMatchEntry, AppEntryInput, EntityInput, InstantItem, MemoryCardInput,
        SaveMemoryCardsRequest,
    };
    use std::fs;

    #[test]
    fn test_hangul_choseong_and_fuzzy() {
        assert!(search::hangul::fuzzy_score("ㅋㅋㅇ", "카카오톡").is_some());
        assert!(search::hangul::fuzzy_score("ㄱㅈㅅ", "2025_견적서_최종.hwpx").is_some());
        assert!(search::hangul::fuzzy_score("saf", "Safari").is_some());
        assert!(search::hangul::fuzzy_score("zzz", "카카오톡").is_none());
        // macOS APFS NFD -> NFC normalization test
        let nfd = "SHAI_CB_D0211_\u{1106}\u{1169}\u{1103}\u{1166}\u{11AF}\u{110C}\u{1165}\u{11BC}\u{110B}\u{1174}\u{1109}\u{1165}.hwp";
        let nfc = search::hangul::normalize_hangul_nfc(nfd);
        assert_eq!(nfc, "SHAI_CB_D0211_모델정의서.hwp");
    }

    /// Builds a DB with 3 docs in an AI-excluded folder (newest) and 2 normal docs (older),
    /// so a naive "take the newest N pending" batch would consist only of excluded docs.
    fn db_with_excluded_folder() -> (Database, std::path::PathBuf, Vec<String>) {
        let tmp_dir = std::env::temp_dir().join(format!(
            "bbama_privacy_test_{}_{}",
            std::process::id(),
            std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
        ));
        let _ = fs::remove_dir_all(&tmp_dir);
        let secret = tmp_dir.join("Documents/계약서");
        let similar = tmp_dir.join("Documents/계약서2");
        let normal = tmp_dir.join("Documents/일반");
        for d in [&secret, &similar, &normal] {
            fs::create_dir_all(d).unwrap();
        }
        let mut db = Database::open_in_memory().unwrap();
        let mut add = |path: std::path::PathBuf, body: &str| {
            fs::write(&path, body).unwrap();
            let parsed = parser::markdown::parse_native_file(&path, &tmp_dir).unwrap();
            db.upsert_parsed_document(&parsed).unwrap();
        };
        add(normal.join("회의록.md"), "# 회의록\n방화벽 점검 회의");
        add(similar.join("비슷한이름.md"), "# 비슷한 폴더\n이름만 비슷한 폴더의 문서");
        for i in 0..3 {
            add(secret.join(format!("비밀{}.md", i)), &format!("# 비밀 {}\n주민번호 900101-1234567 계약", i));
        }
        // Make the excluded docs the newest so they sort first.
        db.conn
            .execute(
                "UPDATE documents SET mtime = mtime + 1000 WHERE path LIKE '%/계약서/%'",
                [],
            )
            .unwrap();
        let excluded = vec![format!("{}/", secret.display())];
        (db, tmp_dir, excluded)
    }

    #[test]
    fn test_pending_cards_skip_excluded_dirs_without_looping() {
        let (mut db, tmp_dir, excluded) = db_with_excluded_folder();

        // Same loop shape as MemoryCardBuilder.buildAllPending: fetch, "generate", save, repeat until empty.
        let mut iterations = 0;
        let mut carded: Vec<String> = Vec::new();
        loop {
            iterations += 1;
            assert!(iterations < 10, "card loop did not terminate");
            let batch = db.get_pending_card_batch(1, &excluded).unwrap();
            if batch.is_empty() {
                break;
            }
            for doc in &batch {
                assert!(!doc.folder_path.ends_with("계약서"), "excluded doc leaked: {}", doc.filename);
                carded.push(doc.filename.clone());
            }
            let cards = batch
                .iter()
                .map(|d| MemoryCardInput {
                    doc_id: d.doc_id,
                    one_line_summary: "요약".into(),
                    colloquial_tags: vec![],
                    doc_type: "".into(),
                    period_hint: "".into(),
                    entities: vec![],
                })
                .collect();
            db.save_memory_cards(&SaveMemoryCardsRequest { provider: "claude".into(), cards })
                .unwrap();
        }
        carded.sort();
        assert_eq!(carded, vec!["비슷한이름.md".to_string(), "회의록.md".to_string()]);
        // 2 normal docs, one per batch, then one empty fetch ends the loop.
        assert_eq!(iterations, 3);

        // Without exclusions the 3 excluded docs are still pending (nothing was lost or marked).
        assert_eq!(db.get_pending_card_batch(10, &[]).unwrap().len(), 3);
        let _ = fs::remove_dir_all(&tmp_dir);
    }

    #[test]
    fn test_ai_candidates_leave_out_excluded_dirs() {
        let (db, tmp_dir, excluded) = db_with_excluded_folder();
        let all = search::catalog::collect_ai_candidates(&db, "계약 비밀", 50, &[]).unwrap();
        assert_eq!(all.total_docs, 5);
        assert!(all.stable_catalog_text.contains("비밀0.md"));

        let filtered = search::catalog::collect_ai_candidates(&db, "계약 비밀", 50, &excluded).unwrap();
        assert_eq!(filtered.total_docs, 2);
        assert_eq!(filtered.candidate_count, 2);
        assert!(!filtered.stable_catalog_text.contains("비밀"), "{}", filtered.stable_catalog_text);
        assert!(!filtered.stable_catalog_text.contains("900101"));
        assert!(filtered.stable_catalog_text.contains("비슷한이름.md"));
        assert!(filtered.stable_catalog_text.contains("회의록.md"));
        let excluded_ids: Vec<i64> = db
            .conn
            .prepare("SELECT id FROM documents WHERE path LIKE '%/계약서/%'")
            .unwrap()
            .query_map([], |r| r.get(0))
            .unwrap()
            .map(|r| r.unwrap())
            .collect();
        for id in excluded_ids {
            assert!(!filtered.fts_hint_doc_ids.contains(&id));
            assert!(!filtered.graph_hint_doc_ids.contains(&id));
        }
        let _ = fs::remove_dir_all(&tmp_dir);
    }

    #[test]
    fn test_calculator() {
        assert_eq!(
            search::calculator::evaluate_expression("1200 * 12 + 500"),
            Some("14,900".to_string())
        );
        assert_eq!(
            search::calculator::evaluate_expression("(10 + 5) / 2"),
            Some("7.5".to_string())
        );
        assert_eq!(search::calculator::evaluate_expression("2025"), None);
    }

    #[test]
    fn test_full_pipeline_fts_graph_and_dual_cache() {
        let tmp_dir = std::env::temp_dir().join(format!("bbama_test_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp_dir);
        let docs_dir = tmp_dir.join("Documents/2025_사업/A사");
        let ignored_dir = tmp_dir.join("Library/CloudStorage/GoogleDrive");
        fs::create_dir_all(&docs_dir).unwrap();
        fs::create_dir_all(&ignored_dir).unwrap();

        let md_path = docs_dir.join("정보보호_실태점검_조치결과.md");
        fs::write(
            &md_path,
            "# 정보보호 실태점검 조치결과\n\n## 1. 개요\nA사 김대리 협업 보안 점검 결과.\n\n## 2. 조치 표\n| 항목 | 결과 |\n| --- | --- |\n| 방화벽 | 완료 |\n",
        )
        .unwrap();
        // Should be ignored because it's inside Library/CloudStorage
        fs::write(ignored_dir.join("cloud_secret.md"), "# Should be ignored").unwrap();

        let mut db = Database::open_in_memory().unwrap();

        // 1. Scan diff excludes Library/CloudStorage
        let diff = scanner::walker::scan_diff(&db, &tmp_dir, &ScanConfig::default()).unwrap();
        assert_eq!(diff.native_files.len(), 1);
        assert_eq!(diff.kordoc_files.len(), 0);

        // 2. Native parse & upsert
        let parsed = parser::markdown::parse_native_file(&md_path, &tmp_dir).unwrap();
        let up = db.upsert_parsed_document(&parsed).unwrap();
        assert!(!up.card_reused_from_hash);

        // 3. Save AI memory card + entities
        let saved = db
            .save_memory_cards(&SaveMemoryCardsRequest {
                provider: "claude".to_string(),
                cards: vec![MemoryCardInput {
                    doc_id: up.doc_id,
                    one_line_summary: "작년 하반기 보안 감사 대응 및 방화벽 조치 결과".to_string(),
                    colloquial_tags: vec!["보안감사".into(), "해킹대응".into(), "방화벽".into()],
                    doc_type: "보고서".into(),
                    period_hint: "2025-H2".into(),
                    entities: vec![
                        EntityInput {
                            kind: "person".into(),
                            name: "김대리".into(),
                        },
                        EntityInput {
                            kind: "org".into(),
                            name: "A사".into(),
                        },
                    ],
                }],
            })
            .unwrap();
        assert_eq!(saved, 1);

        // 4. Instant search finds via colloquial tag ("보안감사") & Korean app choseong ("ㅋㅋㅇ")
        let instant = search::instant::instant_search(
            &db,
            &InstantSearchRequest {
                include_folders: true,
                query: "보안감사".to_string(),
                utc_offset_secs: None,
                apps: vec![AppEntryInput {
                    name: "KakaoTalk".into(),
                    localized_name: Some("카카오톡".into()),
                    path: "/Applications/KakaoTalk.app".into(),
                    bundle_id: "com.kakao.KakaoTalkMac".into(),
                    launch_count: 5,
                }],
                limit: 10,
            },
        )
        .unwrap();
        assert!(instant.items.iter().any(|it| matches!(
            it,
            InstantItem::Document { doc_id, .. } if *doc_id == up.doc_id
        )));

        // 5. AI candidate catalog is deterministic (Prompt Cache friendly!)
        let cand1 = search::catalog::collect_ai_candidates(&db, "김대리 보안 감사 뭐더라", 50, &[]).unwrap();
        let cand2 = search::catalog::collect_ai_candidates(&db, "방화벽 점검 파일", 50, &[]).unwrap();
        assert_eq!(cand1.stable_catalog_text, cand2.stable_catalog_text);
        assert!(cand1.graph_hint_doc_ids.contains(&up.doc_id));

        // 6. Local AI search cache hit with normalized query ("뭐더라" stripped)
        search::catalog::store_ai_cache(
            &db,
            &AiCacheStoreRequest {
                query: "김대리 보안 감사 뭐더라?".into(),
                provider: "claude".into(),
                model: "haiku".into(),
                matches: vec![AiMatchEntry {
                    doc_id: up.doc_id,
                    confidence: 0.96,
                    reason: "A사 김대리 협업 보안 점검 조치 결과 문서".into(),
                }],
            },
        )
        .unwrap();
        let hit = search::catalog::lookup_ai_cache(&db, "김대리 보안 감사 어디있지", "claude", "haiku")
            .unwrap();
        assert!(hit.hit);
        assert_eq!(hit.matches[0].doc_id, up.doc_id);

        // 7. File moved to another folder -> BLAKE3 hash cache reuses memory card without AI!
        let moved_path = tmp_dir.join("Documents/이동된_문서.md");
        fs::rename(&md_path, &moved_path).unwrap();
        db.delete_document(&md_path.to_string_lossy()).unwrap();
        let parsed_moved = parser::markdown::parse_native_file(&moved_path, &tmp_dir).unwrap();
        let up2 = db.upsert_parsed_document(&parsed_moved).unwrap();
        assert!(up2.card_reused_from_hash);

        let stats = db.get_stats().unwrap();
        assert_eq!(stats.hash_card_reuses, 1);
        assert_eq!(stats.ai_cache_total_hits, 1);

        let _ = fs::remove_dir_all(&tmp_dir);
    }

    fn text_fixture_doc(dir: &std::path::Path, name: &str, sections: Vec<(&str, &str)>) -> ParsedDocInput {
        fs::create_dir_all(dir).unwrap();
        let path = dir.join(name);
        fs::write(&path, "fixture").unwrap();
        ParsedDocInput {
            path: path.to_string_lossy().to_string(),
            home_path: dir.parent().unwrap().to_string_lossy().to_string(),
            title: Some("제목".into()),
            toc: vec!["1. 개요".into(), "2. 견적".into()],
            has_tables: false,
            preview: "미리보기".into(),
            sections: sections
                .into_iter()
                .map(|(h, c)| models::SectionInput {
                    heading_path: h.into(),
                    content: c.into(),
                    has_table: false,
                })
                .collect(),
        }
    }

    #[test]
    fn test_get_document_text_full_missing_and_truncated() {
        let tmp_dir = std::env::temp_dir().join(format!("bbama_text_test_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp_dir);
        let mut db = Database::open_in_memory().unwrap();

        let doc = text_fixture_doc(
            &tmp_dir.join("문서"),
            "2026_견적서.hwp",
            vec![("1. 개요", "원오디너리맨션 견적 개요"), ("2. 견적", "의자 4개 1,200,000원")],
        );
        let up = db.upsert_parsed_document(&doc).unwrap();

        // Full text, sections in order, TOC and metadata.
        let t = db.get_document_text(up.doc_id, 10_000).unwrap();
        assert!(t.found);
        assert_eq!(t.filename, "2026_견적서.hwp");
        assert_eq!(t.folder_path, "문서");
        assert_eq!(t.ext, "hwp");
        assert_eq!(t.parse_status, "ok");
        assert_eq!(t.toc_text, "1. 개요 > 2. 견적");
        assert_eq!(t.mtime_date.len(), 10);
        assert_eq!(t.sections.len(), 2);
        assert_eq!(t.sections[1].content, "의자 4개 1,200,000원");
        assert!(!t.truncated);
        assert_eq!(t.returned_chars, t.total_chars);

        // Missing id -> found = false, no error.
        let missing = db.get_document_text(999_999, 10_000).unwrap();
        assert!(!missing.found);
        assert!(missing.sections.is_empty());

        // Truncation counts characters (not bytes) and stops mid-section.
        let cut = db.get_document_text(up.doc_id, 10).unwrap();
        assert!(cut.truncated);
        assert_eq!(cut.returned_chars, 10);
        let joined: String = cut.sections.iter().map(|s| format!("{}{}", s.heading, s.content)).collect();
        assert_eq!(joined.chars().count(), 10);
        assert_eq!(cut.total_chars, t.total_chars);

        // Exactly at the boundary of the first section: second section is dropped, not split.
        let first_len = "1. 개요".chars().count() + "원오디너리맨션 견적 개요".chars().count();
        let edge = db.get_document_text(up.doc_id, first_len).unwrap();
        assert!(edge.truncated);
        assert_eq!(edge.sections.len(), 1);
        assert_eq!(edge.returned_chars, first_len);

        // A later parse failure hides the stale text and reports the error.
        db.mark_parse_failed(&ParseFailureInput {
            path: doc.path.clone(),
            home_path: doc.home_path.clone(),
            error: "kordoc: 암호화된 문서".into(),
        })
        .unwrap();
        let failed = db.get_document_text(up.doc_id, 10_000).unwrap();
        assert!(failed.found);
        assert_eq!(failed.parse_status, "failed");
        assert_eq!(failed.parse_error.as_deref(), Some("kordoc: 암호화된 문서"));
        assert!(failed.sections.is_empty());

        let _ = fs::remove_dir_all(&tmp_dir);
    }

    #[test]
    fn test_get_document_text_ffi_json_and_cap() {
        let tmp_dir = std::env::temp_dir().join(format!("bbama_text_ffi_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp_dir);
        fs::create_dir_all(&tmp_dir).unwrap();
        let db_path = tmp_dir.join("index.db");
        let core = bbama_open(CString::new(db_path.to_string_lossy().as_ref()).unwrap().as_ptr());
        assert!(!core.is_null());

        let big = "가".repeat(DOCUMENT_TEXT_MAX_CHARS + 50);
        let doc = text_fixture_doc(&tmp_dir.join("home"), "big.hwpx", vec![("", big.as_str())]);
        let json = CString::new(serde_json::to_string(&doc).unwrap()).unwrap();
        let up_ptr = bbama_upsert_parsed_doc(core, json.as_ptr());
        let up: serde_json::Value =
            serde_json::from_str(unsafe { CStr::from_ptr(up_ptr) }.to_str().unwrap()).unwrap();
        unsafe { bbama_free_string(up_ptr) };
        let doc_id = up["data"]["doc_id"].as_i64().unwrap();

        // max_chars above the hard ceiling is clamped.
        let ptr = bbama_get_document_text(core, doc_id, i32::MAX);
        let v: serde_json::Value =
            serde_json::from_str(unsafe { CStr::from_ptr(ptr) }.to_str().unwrap()).unwrap();
        unsafe { bbama_free_string(ptr) };
        assert_eq!(v["ok"], true);
        assert_eq!(v["data"]["truncated"], true);
        assert_eq!(v["data"]["returned_chars"].as_u64().unwrap() as usize, DOCUMENT_TEXT_MAX_CHARS);
        assert_eq!(v["data"]["total_chars"].as_u64().unwrap() as usize, DOCUMENT_TEXT_MAX_CHARS + 50);

        // Missing id still returns ok with found = false; null core is an error.
        let ptr = bbama_get_document_text(core, 424242, 100);
        let v: serde_json::Value =
            serde_json::from_str(unsafe { CStr::from_ptr(ptr) }.to_str().unwrap()).unwrap();
        unsafe { bbama_free_string(ptr) };
        assert_eq!(v["ok"], true);
        assert_eq!(v["data"]["found"], false);
        let ptr = bbama_get_document_text(std::ptr::null_mut(), 1, 100);
        let v: serde_json::Value =
            serde_json::from_str(unsafe { CStr::from_ptr(ptr) }.to_str().unwrap()).unwrap();
        unsafe { bbama_free_string(ptr) };
        assert_eq!(v["ok"], false);

        unsafe { bbama_close(core) };
        let _ = fs::remove_dir_all(&tmp_dir);
    }
}
