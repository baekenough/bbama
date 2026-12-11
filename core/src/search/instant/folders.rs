//! Folder results for the instant launcher (`kind: "folder"`).
//!
//! Folders are derived from the indexed documents' folder paths, so typing never walks the file
//! system: one grouped query over `documents` gives every folder that directly holds documents, and
//! their ancestors (up to the indexed root) are added with recursive document counts.
//!
//! Which ancestors are shown: everything below the home folder whose path does not pass through a
//! default-excluded or hidden folder. Documents under such a folder only exist when the user included
//! it on purpose (e.g. `~/Library/CloudStorage/OneDrive-…`), so the system containers above that
//! root (`Library`, `Library/CloudStorage`) are skipped: from the excluded component down, a folder
//! that holds no documents itself and has a single child is treated as a pass-through, and only the
//! first folder that branches (or holds documents) and everything below it is listed. Documents
//! outside the home folder are handled the same way from their first path component.

use std::cell::Cell;
use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::path::{Component, Path, PathBuf};

use crate::db::{Database, DbResult};
use crate::models::InstantItem;
use crate::scanner::filter::DEFAULT_EXCLUDED_DIR_NAMES;
use crate::search::hangul;

/// At most this many folder rows per query, so folders never flood the document results.
pub const MAX_FOLDER_ROWS: usize = 3;

const SCORE_EXACT: f64 = 1000.0;
const SCORE_CORE_EXACT: f64 = 980.0;
const SCORE_PREFIX: f64 = 780.0;
const SCORE_CONTAINS: f64 = 560.0;
const SCORE_ALL_TOKENS: f64 = 520.0;
const SCORE_CHOSEONG_PREFIX: f64 = 420.0;
const SCORE_CHOSEONG_CONTAINS: f64 = 360.0;

#[derive(Debug, Clone, PartialEq)]
pub struct FolderEntry {
    /// Path relative to the home folder (as in `documents.folder_path`), Hangul NFC.
    pub rel_path: String,
    /// Last path component, Hangul NFC.
    pub name: String,
    /// Absolute path as stored by the scanner (not re-normalized, so it opens as-is).
    pub abs_path: String,
    /// Documents in this folder and all of its subfolders.
    pub doc_count: i64,
}

#[derive(Default)]
struct Node {
    abs_path: Option<PathBuf>,
    direct: i64,
    total: i64,
    children: Vec<String>,
}

thread_local! {
    /// `include_folders` of the instant-search request being served on this thread.
    static INCLUDE_FOLDERS: Cell<bool> = const { Cell::new(true) };
}

/// Reads `include_folders` from the instant-search request JSON (missing key or bad JSON = true)
/// so the request struct itself stays unchanged. The FFI calls this right before
/// `instant::instant_search`, which consumes it with [`take_include_folders`].
pub fn note_request_options(req_json: &str) {
    #[derive(serde::Deserialize)]
    struct Opts {
        #[serde(default = "yes")]
        include_folders: bool,
    }
    fn yes() -> bool {
        true
    }
    let include = serde_json::from_str::<Opts>(req_json)
        .map(|o| o.include_folders)
        .unwrap_or(true);
    INCLUDE_FOLDERS.with(|c| c.set(include));
}

/// The flag noted for the current request, reset to the default (on) for the next one.
pub fn take_include_folders() -> bool {
    INCLUDE_FOLDERS.with(|c| c.replace(true))
}

/// Folder rows for the instant launcher, scored on the same scale as documents and apps
/// (exact folder name ≈ 1000, prefix ≈ 780, substring ≈ 560, initial consonants ≤ 420).
pub fn folder_rows(db: &Database, query: &str) -> DbResult<Vec<(f64, InstantItem)>> {
    let hits = search_folders(db, query, MAX_FOLDER_ROWS)?;
    Ok(hits
        .into_iter()
        .map(|(score, f)| {
            let parent = Path::new(&f.rel_path)
                .parent()
                .map(|p| p.to_string_lossy().to_string())
                .filter(|p| !p.is_empty())
                .unwrap_or_else(|| "~".to_string());
            (
                score,
                InstantItem::Folder {
                    path: f.abs_path,
                    name: f.name,
                    parent_path: parent,
                    doc_count: f.doc_count,
                    score,
                },
            )
        })
        .collect())
}

/// Best-matching folders for `query`, highest score first, at most `max` entries.
pub fn search_folders(db: &Database, query: &str, max: usize) -> DbResult<Vec<(f64, FolderEntry)>> {
    let q = hangul::normalize_hangul_nfc(query.trim()).to_lowercase();
    if q.is_empty() || max == 0 {
        return Ok(vec![]);
    }
    let folders = cached_folders(db)?;
    let mut hits: Vec<(f64, FolderEntry)> = folders
        .iter()
        .filter_map(|f| match_folder(&q, f).map(|s| (s, f.clone())))
        .collect();
    hits.sort_by(|a, b| {
        b.0.partial_cmp(&a.0)
            .unwrap_or(std::cmp::Ordering::Equal)
            .then(b.1.doc_count.cmp(&a.1.doc_count))
            .then(a.1.rel_path.cmp(&b.1.rel_path))
    });
    hits.truncate(max);
    Ok(hits)
}

type FolderCacheKey = (PathBuf, i64, i64, f64);
static FOLDER_CACHE: Mutex<Option<(FolderCacheKey, Arc<Vec<FolderEntry>>)>> = Mutex::new(None);

/// [`collect_folders`], rebuilt only when the documents table changed (row count, newest id or the
/// latest `indexed_at`, which moves on every insert, re-parse and failure record). In-memory
/// databases (tests) are never cached.
fn cached_folders(db: &Database) -> DbResult<Arc<Vec<FolderEntry>>> {
    if db.path.as_os_str() == ":memory:" {
        return Ok(Arc::new(collect_folders(db)?));
    }
    let (count, max_id, max_indexed): (i64, i64, f64) = db.conn.query_row(
        "SELECT COUNT(*), COALESCE(MAX(id), 0), COALESCE(MAX(indexed_at), 0) FROM documents",
        [],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
    )?;
    let key: FolderCacheKey = (db.path.clone(), count, max_id, max_indexed);
    if let Ok(guard) = FOLDER_CACHE.lock() {
        if let Some((k, v)) = guard.as_ref() {
            if *k == key {
                return Ok(Arc::clone(v));
            }
        }
    }
    let fresh = Arc::new(collect_folders(db)?);
    if let Ok(mut guard) = FOLDER_CACHE.lock() {
        *guard = Some((key, Arc::clone(&fresh)));
    }
    Ok(fresh)
}

/// Strips leading numbering / punctuation used to sort folders: `02.위탁` -> `위탁`, `01. 라보엘` -> `라보엘`.
pub fn core_name(name: &str) -> &str {
    name.trim_start_matches(|c: char| {
        c.is_ascii_digit() || c.is_whitespace() || matches!(c, '.' | '_' | '-' | ')' | '(' | '[' | ']' | '#')
    })
}

/// Score of folder `f` for an already NFC-normalized, lower-cased query; `None` = no match.
pub fn match_folder(q: &str, f: &FolderEntry) -> Option<f64> {
    let name = f.name.to_lowercase();
    let core = core_name(&name);
    let q_len = q.chars().count();
    let base = if name == q {
        Some(SCORE_EXACT)
    } else if q_len < 2 {
        None
    } else if !core.is_empty() && core == q {
        Some(SCORE_CORE_EXACT)
    } else if name.starts_with(q) || (!core.is_empty() && core.starts_with(q)) {
        Some(SCORE_PREFIX - name.chars().count() as f64 * 0.5)
    } else if let Some(pos) = name.find(q) {
        Some(SCORE_CONTAINS - (name[..pos].chars().count() as f64 * 2.0).min(60.0))
    } else if q.split_whitespace().count() >= 2 {
        // "위탁 라보엘": every word appears in the folder path and the last one in the folder's own name.
        let rel = f.rel_path.to_lowercase();
        let words: Vec<&str> = q.split_whitespace().collect();
        let last = words[words.len() - 1];
        (words.iter().all(|w| rel.contains(w)) && name.contains(last)).then_some(SCORE_ALL_TOKENS)
    } else {
        choseong_score(q, &name, core)
    }?;
    let size_bonus = ((f.doc_count.max(0) as f64) + 1.0).ln() * 6.0;
    let depth_penalty = (f.rel_path.matches('/').count() as f64 * 2.0).min(20.0);
    Some(base + size_bonus - depth_penalty)
}

fn choseong_score(q: &str, name: &str, core: &str) -> Option<f64> {
    let q_chars: Vec<char> = q.chars().filter(|c| !c.is_whitespace()).collect();
    if q_chars.len() < 2 || !q_chars.iter().all(|c| hangul::is_choseong_char(*c)) {
        return None;
    }
    let q_cho: String = q_chars.into_iter().collect();
    let name_cho = hangul::extract_choseong(name);
    let core_cho = hangul::extract_choseong(core);
    if name_cho.starts_with(&q_cho) || core_cho.starts_with(&q_cho) {
        Some(SCORE_CHOSEONG_PREFIX)
    } else if name_cho.contains(&q_cho) {
        Some(SCORE_CHOSEONG_CONTAINS)
    } else {
        None
    }
}

fn is_excluded_component(name: &str) -> bool {
    name.starts_with('.') || DEFAULT_EXCLUDED_DIR_NAMES.contains(&name)
}

/// All listable folders that contain indexed documents (see the module docs for which ancestors count).
pub fn collect_folders(db: &Database) -> DbResult<Vec<FolderEntry>> {
    let mut stmt = db
        .conn
        .prepare("SELECT folder_path, COUNT(*), MIN(path) FROM documents GROUP BY folder_path")?;
    let groups: Vec<(String, i64, String)> = stmt
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
        .collect::<Result<_, _>>()?;

    let mut nodes: HashMap<String, Node> = HashMap::new();
    // Folders whose documents live outside the home folder: rel path is the absolute path minus "/".
    let mut outside_home: HashMap<String, bool> = HashMap::new();

    for (folder_path, count, sample) in groups {
        let rel = hangul::normalize_hangul_nfc(folder_path.trim_matches('/'));
        if rel.is_empty() || rel == "~" {
            continue;
        }
        let comps: Vec<&str> = rel.split('/').filter(|c| !c.is_empty()).collect();
        let Some(abs_dir) = Path::new(&sample).parent() else { continue };
        let abs_comps: Vec<Component> = abs_dir.components().collect();
        // The stored folder path must be the tail of the document's real parent folder.
        let tail_ok = abs_comps.len() >= comps.len()
            && abs_comps[abs_comps.len() - comps.len()..]
                .iter()
                .zip(&comps)
                .all(|(a, c)| hangul::normalize_hangul_nfc(&a.as_os_str().to_string_lossy()) == *c);
        if !tail_ok {
            continue;
        }
        let is_outside = abs_comps.len() == comps.len() + 1; // only the root "/" precedes the rel path
        for k in 1..=comps.len() {
            let key = comps[..k].join("/");
            let drop = comps.len() - k;
            let abs: PathBuf = abs_comps[..abs_comps.len() - drop].iter().collect();
            let node = nodes.entry(key.clone()).or_default();
            node.total += count;
            if k == comps.len() {
                node.direct += count;
            }
            if node.abs_path.is_none() {
                node.abs_path = Some(abs);
            }
            outside_home.entry(key.clone()).or_insert(is_outside);
            if k > 1 {
                let parent = comps[..k - 1].join("/");
                let p = nodes.entry(parent).or_default();
                if !p.children.contains(&key) {
                    p.children.push(key);
                }
            }
        }
    }

    let is_pass_through = |key: &str| -> bool {
        nodes
            .get(key)
            .map(|n| n.direct == 0 && n.children.len() == 1)
            .unwrap_or(true)
    };

    let mut out = Vec::new();
    for (key, node) in &nodes {
        let comps: Vec<&str> = key.split('/').collect();
        let boundary = if outside_home.get(key).copied().unwrap_or(false) {
            Some(0)
        } else {
            comps.iter().position(|c| is_excluded_component(c))
        };
        if let Some(b) = boundary {
            // Listed only if some folder from the boundary down to this one is not a pass-through.
            let listed = (b + 1..=comps.len()).any(|k| !is_pass_through(&comps[..k].join("/")));
            if !listed {
                continue;
            }
        }
        let Some(abs) = &node.abs_path else { continue };
        out.push(FolderEntry {
            rel_path: key.clone(),
            name: comps[comps.len() - 1].to_string(),
            abs_path: abs.to_string_lossy().to_string(),
            doc_count: node.total,
        });
    }
    out.sort_by(|a, b| a.rel_path.cmp(&b.rel_path));
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::models::{InstantSearchRequest, ParsedDocInput};
    use crate::search::instant;
    use std::time::Instant;

    struct Fixture {
        db: Database,
        root: PathBuf,
        home: String,
    }

    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.root);
        }
    }

    fn add_file(db: &mut Database, home: &str, path: &str, body: &str) {
        let p = Path::new(path);
        std::fs::create_dir_all(p.parent().unwrap()).unwrap();
        std::fs::write(p, body).unwrap();
        db.upsert_parsed_document(&ParsedDocInput {
            path: path.to_string(),
            home_path: home.to_string(),
            title: None,
            toc: vec![],
            has_tables: false,
            preview: body.to_string(),
            sections: vec![],
        })
        .unwrap();
    }

    fn names(v: &[FolderEntry]) -> Vec<String> {
        v.iter().map(|f| f.rel_path.clone()).collect()
    }

    fn fixture(tag: &str) -> Fixture {
        let root = std::env::temp_dir().join(format!("bbama_folders_{tag}_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let home = root.join("home").to_string_lossy().to_string();
        let mut db = Database::open_in_memory().unwrap();
        for rel in [
            "Desktop/회사/02.위탁/라보엘/리스트.md",
            "Desktop/회사/02.위탁/라보엘/정산.md",
            "Desktop/회사/02.위탁/정산 요약.md",
            "Desktop/회사/01.매출/11월.md",
            "Downloads/위탁계약서.md",
            "메모.md",
        ] {
            add_file(&mut db, &home, &format!("{home}/{rel}"), "본문");
        }
        // Included cloud root under ~/Library, written with an NFD name like macOS gives it.
        let nfd = "Library/CloudStorage/OneDrive-\u{1100}\u{1162}\u{110B}\u{1175}\u{11AB}";
        add_file(&mut db, &home, &format!("{home}/{nfd}/0.위탁자 공유/목록.md"), "f");
        add_file(&mut db, &home, &format!("{home}/{nfd}/01.매출/G11.md"), "g");
        // Outside the home folder (e.g. an included external disk).
        let ext = root.join("ext/Volumes/Disk/자료/렌탈/견적.md");
        add_file(&mut db, &home, &ext.to_string_lossy(), "h");
        Fixture { db, root, home }
    }

    #[test]
    fn collects_ancestors_with_recursive_counts() {
        let fx = fixture(line!().to_string().as_str());
        let db = &fx.db;
        let all = collect_folders(db).unwrap();
        let get = |rel: &str| all.iter().find(|f| f.rel_path == rel).cloned();
        assert_eq!(get("Desktop/회사/02.위탁").unwrap().doc_count, 3);
        assert_eq!(get("Desktop/회사/02.위탁/라보엘").unwrap().doc_count, 2);
        assert_eq!(get("Desktop/회사").unwrap().doc_count, 4);
        assert_eq!(get("Desktop").unwrap().doc_count, 4);
        assert_eq!(
            get("Desktop/회사/02.위탁").unwrap().abs_path,
            format!("{}/Desktop/회사/02.위탁", fx.home)
        );
        // The home folder itself is never a row.
        assert!(get("~").is_none());
    }

    #[test]
    fn skips_system_containers_above_an_included_root() {
        let fx = fixture(line!().to_string().as_str());
        let db = &fx.db;
        let all = names(&collect_folders(db).unwrap());
        assert!(!all.contains(&"Library".to_string()), "{all:?}");
        assert!(!all.contains(&"Library/CloudStorage".to_string()), "{all:?}");
        // The included root branches into two folders, so it and its children are listed (NFC names).
        assert!(all.contains(&"Library/CloudStorage/OneDrive-개인".to_string()), "{all:?}");
        assert!(all.contains(&"Library/CloudStorage/OneDrive-개인/0.위탁자 공유".to_string()));
        // Outside home: every folder above the one holding documents is a single-child pass-through.
        let outside: Vec<&String> = all.iter().filter(|p| p.contains("Volumes")).collect();
        assert_eq!(outside.len(), 1, "{all:?}");
        assert!(outside[0].ends_with("ext/Volumes/Disk/자료/렌탈"), "{all:?}");
        assert!(!all.iter().any(|p| p.ends_with("/ext") || p.ends_with("Volumes/Disk/자료")), "{all:?}");
        // The NFD-stored cloud path opens as stored.
        let od = collect_folders(db)
            .unwrap()
            .into_iter()
            .find(|f| f.rel_path == "Library/CloudStorage/OneDrive-개인")
            .unwrap();
        assert!(od.abs_path.starts_with(&format!("{}/Library/CloudStorage/OneDrive-", fx.home)));
        assert!(Path::new(&od.abs_path).is_dir());
        assert_eq!(od.name, "OneDrive-개인");
    }

    #[test]
    fn numbered_folder_matches_its_plain_name_first() {
        let fx = fixture(line!().to_string().as_str());
        let db = &fx.db;
        let hits = search_folders(db, "위탁", 3).unwrap();
        assert_eq!(hits[0].1.rel_path, "Desktop/회사/02.위탁");
        assert!(hits.len() <= 3);
        // Prefix / contains matches rank below the numbered exact match.
        assert!(hits.iter().skip(1).all(|(s, _)| *s < hits[0].0));
        let hits = search_folders(db, "매출", 3).unwrap();
        assert_eq!(hits.len(), 2);
        assert!(hits.iter().all(|(_, f)| f.name == "01.매출"));
        // NFD query, upper/lower case, choseong.
        let nfd_q = "\u{1105}\u{1161}\u{1107}\u{1169}\u{110B}\u{1166}\u{11AF}"; // 라보엘 (NFD)
        assert_eq!(search_folders(db, nfd_q, 3).unwrap()[0].1.name, "라보엘");
        assert_eq!(search_folders(db, "onedrive", 3).unwrap()[0].1.name, "OneDrive-개인");
        assert_eq!(search_folders(db, "ㄹㅂㅇ", 3).unwrap()[0].1.name, "라보엘");
        // Multi-word: every word on the path, last word in the folder name.
        assert_eq!(search_folders(db, "위탁 라보엘", 3).unwrap()[0].1.name, "라보엘");
        // One character (other than an exact name) and unknown words give nothing.
        assert!(search_folders(db, "위", 3).unwrap().is_empty());
        assert!(search_folders(db, "없는폴더", 3).unwrap().is_empty());
    }

    /// Requests are built from JSON so fields added to the request later need no change here.
    fn request(query: &str, limit: usize, with_app: bool) -> InstantSearchRequest {
        let apps = if with_app {
            serde_json::json!([{ "name": "Notes", "localized_name": null, "path": "/Applications/Notes.app",
                                 "bundle_id": "com.apple.Notes", "launch_count": 0 }])
        } else {
            serde_json::json!([])
        };
        serde_json::from_value(serde_json::json!({ "query": query, "apps": apps, "limit": limit })).unwrap()
    }

    fn non_folder_ids(items: &[InstantItem]) -> Vec<String> {
        items
            .iter()
            .filter(|i| !matches!(i, InstantItem::Folder { .. }))
            .map(|i| serde_json::to_string(i).unwrap())
            .collect()
    }

    #[test]
    fn instant_search_interleaves_capped_folders_without_reordering_documents() {
        let fx = fixture(line!().to_string().as_str());
        let db = &fx.db;
        let req = request("위탁", 12, true);
        note_request_options(r#"{"include_folders":false}"#);
        let plain = instant::instant_search(db, &req).unwrap();
        assert!(plain.items.iter().all(|i| !matches!(i, InstantItem::Folder { .. })));
        // The flag is consumed: the next request is back to the default (on).
        let merged = instant::instant_search(db, &req).unwrap();
        let folders: Vec<&InstantItem> = merged
            .items
            .iter()
            .filter(|i| matches!(i, InstantItem::Folder { .. }))
            .collect();
        assert!(!folders.is_empty() && folders.len() <= MAX_FOLDER_ROWS);
        assert!(matches!(&merged.items[0], InstantItem::Folder { name, .. } if name == "02.위탁"));
        let plain_ids = non_folder_ids(&plain.items);
        let merged_ids = non_folder_ids(&merged.items);
        assert_eq!(&plain_ids[..merged_ids.len()], &merged_ids[..]);
        // JSON shape for the app.
        let v = serde_json::to_value(folders[0]).unwrap();
        assert_eq!(v["kind"], "folder");
        assert_eq!(v["parent_path"], "Desktop/회사");
        assert_eq!(v["doc_count"], 3);
        // Empty query = recent documents only; the limit holds after merging.
        let e = instant::instant_search(db, &request("  ", 12, false)).unwrap();
        assert!(e.items.iter().all(|i| !matches!(i, InstantItem::Folder { .. })));
        assert!(instant::instant_search(db, &request("위탁", 2, false)).unwrap().items.len() <= 2);
        // A document named like the query still comes right after the folder rows.
        let r = instant::instant_search(db, &request("위탁계약서", 12, false)).unwrap();
        assert!(matches!(&r.items[0], InstantItem::Document { filename, .. } if filename == "위탁계약서.md"));
    }

    #[test]
    fn folders_are_hidden_while_an_extension_filter_is_present() {
        let fx = fixture(line!().to_string().as_str());
        let r = instant::instant_search(&fx.db, &request(".md 위탁", 12, false)).unwrap();
        assert!(r.items.iter().all(|i| !matches!(i, InstantItem::Folder { .. })));
        assert!(!r.items.is_empty());
        let r = instant::instant_search(&fx.db, &request("위탁", 12, false)).unwrap();
        assert!(r.items.iter().any(|i| matches!(i, InstantItem::Folder { .. })));
    }

    #[test]
    fn request_flag_defaults_to_on() {
        note_request_options(r#"{"query":"a","apps":[],"limit":5}"#);
        assert!(take_include_folders());
        note_request_options(r#"{"query":"a","include_folders":false}"#);
        assert!(!take_include_folders());
        assert!(take_include_folders(), "reset after one request");
        note_request_options("not json");
        assert!(take_include_folders());
    }

    #[test]
    fn file_database_cache_follows_changes() {
        let root = std::env::temp_dir().join(format!("bbama_folders_cache_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let home = root.join("home").to_string_lossy().to_string();
        let mut db = Database::open(root.join("index.db")).unwrap();
        add_file(&mut db, &home, &format!("{home}/Desktop/견적/a.md"), "a");
        assert_eq!(search_folders(&db, "견적", 3).unwrap()[0].1.doc_count, 1);
        // Same answer from the cache.
        assert_eq!(search_folders(&db, "견적", 3).unwrap()[0].1.doc_count, 1);
        add_file(&mut db, &home, &format!("{home}/Desktop/견적/b.md"), "b");
        assert_eq!(search_folders(&db, "견적", 3).unwrap()[0].1.doc_count, 2);
        add_file(&mut db, &home, &format!("{home}/Desktop/계약서/c.md"), "c");
        assert_eq!(search_folders(&db, "계약서", 3).unwrap().len(), 1);
        drop(db);
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn core_name_strips_numbering() {
        assert_eq!(core_name("02.위탁"), "위탁");
        assert_eq!(core_name("01. 라보엘"), "라보엘");
        assert_eq!(core_name("0.위탁자 공유"), "위탁자 공유");
        assert_eq!(core_name("2025"), "");
        assert_eq!(core_name("[A] 계약"), "A] 계약");
    }

    /// Manual check against a copy of a real index (never the live one):
    /// `BBAMA_FOLDER_DB=/path/copy.db cargo test -- --ignored real_index_folders --nocapture`
    #[test]
    #[ignore]
    fn real_index_folders() {
        let Ok(p) = std::env::var("BBAMA_FOLDER_DB") else { return };
        let db = Database::open(&p).unwrap();
        let t = Instant::now();
        let all = collect_folders(&db).unwrap();
        println!("folders: {} ({:.1} ms)", all.len(), t.elapsed().as_secs_f64() * 1000.0);
        for q in std::env::var("BBAMA_FOLDER_QUERIES").unwrap_or_default().split(',') {
            if q.is_empty() {
                continue;
            }
            let req = request(q, 12, false);
            let t = Instant::now();
            let r = instant::instant_search(&db, &req).unwrap();
            let ms = t.elapsed().as_secs_f64() * 1000.0;
            let matched = all
                .iter()
                .filter(|f| match_folder(&hangul::normalize_hangul_nfc(q).to_lowercase(), f).is_some())
                .count();
            println!("== {q}: {matched} matching folders, {} rows ({ms:.1} ms)", r.items.len());
            for (i, it) in r.items.iter().enumerate() {
                let v = serde_json::to_value(it).unwrap();
                println!(
                    "  {i:2} {:8} {:7.1} {} | {} | {}",
                    v["kind"].as_str().unwrap_or(""),
                    v["score"].as_f64().unwrap_or(0.0),
                    v.get("name").or(v.get("filename")).and_then(|x| x.as_str()).unwrap_or(""),
                    v.get("parent_path").or(v.get("folder_path")).and_then(|x| x.as_str()).unwrap_or(""),
                    v.get("doc_count").map(|x| x.to_string()).unwrap_or_default()
                );
            }
        }
    }
}
