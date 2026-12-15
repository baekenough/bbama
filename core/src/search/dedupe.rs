//! Collapse byte-identical copies of the same document in instant search results.
//!
//! The same file often lives in several places (Downloads + Desktop, `견적서 (1).pdf`, a backup folder).
//! Instant search listed every copy, so a handful of files could fill the whole result list.
//!
//! This is a post-ranking pass on top of [`instant::instant_search`]: the ranking itself is untouched.
//! Documents with the same BLAKE3 `content_hash` keep only their best-ranked row; the other copies are
//! returned in `duplicates` (keyed by the shown doc id) so the launcher can show "외 N곳" and open them.
//!
//! Not merged:
//! - online-only cloud placeholders (`dataless:` fingerprint = size+mtime+path, not the content),
//! - empty files (every empty file has the same hash),
//! - AI search results (a separate code path).

use rusqlite::params_from_iter;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap, HashSet};

use crate::db::{Database, DbResult};
use crate::models::{InstantItem, InstantSearchRequest, InstantSearchResponse};
use crate::search::instant;

/// Upper bound for the second, wider query used to refill rows freed by collapsing.
const MAX_REFILL_LIMIT: usize = 30;
/// Copies listed per shown row (the badge still counts all of them).
const MAX_COPIES_LISTED: usize = 20;

/// One other location of a collapsed document.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DuplicateCopy {
    pub doc_id: i64,
    pub path: String,
    pub filename: String,
    pub folder_path: String,
    pub mtime: f64,
}

/// `InstantSearchResponse` plus the copies hidden behind each shown row.
/// Serialized flat, so older readers of `items` / `suggest_ai` / `elapsed_ms` keep working.
#[derive(Debug, Clone, Serialize)]
pub struct CollapsedInstantResponse {
    #[serde(flatten)]
    pub inner: InstantSearchResponse,
    /// shown doc id -> other copies (newest first). Omitted when nothing was collapsed.
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    pub duplicates: BTreeMap<i64, Vec<DuplicateCopy>>,
    /// Includes copies beyond the menu limit.
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    pub duplicate_counts: BTreeMap<i64, usize>,
}

#[derive(Deserialize)]
struct CollapseOption {
    #[serde(default = "default_true")]
    collapse_duplicates: bool,
}

fn default_true() -> bool {
    true
}

/// Reads `collapse_duplicates` from the raw request JSON (default true; old callers omit it).
pub fn collapse_requested(req_json: &str) -> bool {
    serde_json::from_str::<CollapseOption>(req_json)
        .map(|o| o.collapse_duplicates)
        .unwrap_or(true)
}

/// Instant search with identical copies collapsed into one row.
pub fn instant_search_collapsed(
    db: &Database,
    req: &InstantSearchRequest,
    collapse: bool,
) -> DbResult<CollapsedInstantResponse> {
    let started = std::time::Instant::now();
    let mut first = instant::instant_search(db, req)?;
    if !collapse {
        return Ok(CollapsedInstantResponse { inner: first, duplicates: BTreeMap::new(), duplicate_counts: BTreeMap::new() });
    }

    let limit = req.limit.clamp(1, 30);
    let hashes = content_hashes(db, &doc_ids(&first.items))?;
    let (mut items, removed) = collapse_items(std::mem::take(&mut first.items), &hashes);

    // Collapsing freed rows: fill them from a wider query, appended after the original order so the
    // top of the list stays exactly what the upstream ranking returned.
    if removed > 0 && items.len() < limit {
        let wide_limit = (limit * 3).clamp(limit, MAX_REFILL_LIMIT);
        if wide_limit > limit {
            // Clone instead of a struct literal so new request fields (filters etc.) carry over.
            let mut wide_req = req.clone();
            wide_req.limit = wide_limit;
            let wide = instant::instant_search(db, &wide_req)?;
            let wide_hashes = content_hashes(db, &doc_ids(&wide.items))?;
            let mut seen_ids: HashSet<i64> = doc_ids(&items).into_iter().collect();
            let mut seen_hashes: HashSet<String> =
                seen_ids.iter().filter_map(|id| hashes.get(id).cloned()).collect();
            let mut seen_other: HashSet<String> = items.iter().filter_map(non_doc_key).collect();
            for item in wide.items {
                if items.len() >= limit {
                    break;
                }
                match &item {
                    InstantItem::Document { doc_id, .. } => {
                        if seen_ids.contains(doc_id) {
                            continue;
                        }
                        if let Some(h) = wide_hashes.get(doc_id) {
                            if !seen_hashes.insert(h.clone()) {
                                continue;
                            }
                        }
                        seen_ids.insert(*doc_id);
                        items.push(item);
                    }
                    _ => {
                        // Apps / calculator already placed by the first query; never duplicate them.
                        if let Some(k) = non_doc_key(&item) {
                            if seen_other.insert(k) {
                                items.push(item);
                            }
                        }
                    }
                }
            }
        }
    }

    let final_hashes = content_hashes(db, &doc_ids(&items))?;
    let shown_hashes: Vec<(i64, String)> = doc_ids(&items)
        .into_iter()
        .filter_map(|id| final_hashes.get(&id).map(|h| (id, h.clone())))
        .collect();
    let mut duplicate_counts = BTreeMap::new();
    let duplicates = other_copies(db, &shown_hashes, &mut duplicate_counts)?;

    // Include duplicate lookup and any refill pass in the latency reported to the UI.
    first.elapsed_ms = started.elapsed().as_secs_f64() * 1000.0;
    first.items = items;
    Ok(CollapsedInstantResponse { inner: first, duplicates, duplicate_counts })
}

fn doc_ids(items: &[InstantItem]) -> Vec<i64> {
    items
        .iter()
        .filter_map(|it| match it {
            InstantItem::Document { doc_id, .. } => Some(*doc_id),
            _ => None,
        })
        .collect()
}

fn non_doc_key(item: &InstantItem) -> Option<String> {
    match item {
        InstantItem::Calculator { expression, .. } => Some(format!("calc:{expression}")),
        InstantItem::App { path, .. } => Some(format!("app:{path}")),
        InstantItem::Document { .. } => None,
        // Result kinds added by other features (e.g. folders) are kept as-is: key them by their
        // serialized form so a refill never repeats one and this match stays exhaustive.
        #[allow(unreachable_patterns)]
        other => serde_json::to_string(other).ok().map(|s| format!("other:{s}")),
    }
}

/// True when `hash` identifies the file content (and so can be shared by real copies).
fn is_mergeable_hash(hash: &str) -> bool {
    !hash.is_empty() && !hash.starts_with("dataless:")
}

/// doc id -> content hash, only for documents whose hash is mergeable and that are non-empty.
fn content_hashes(db: &Database, ids: &[i64]) -> DbResult<HashMap<i64, String>> {
    let mut out = HashMap::new();
    if ids.is_empty() {
        return Ok(out);
    }
    let placeholders = vec!["?"; ids.len()].join(",");
    let sql = format!(
        "SELECT id, content_hash FROM documents WHERE file_size > 0 AND id IN ({placeholders})"
    );
    let mut stmt = db.conn.prepare(&sql)?;
    let rows = stmt.query_map(params_from_iter(ids.iter()), |r| {
        Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?))
    })?;
    for row in rows {
        let (id, hash) = row?;
        if is_mergeable_hash(&hash) {
            out.insert(id, hash);
        }
    }
    Ok(out)
}

/// Keeps the first (best-ranked) document per content hash; returns (items, removed count).
pub fn collapse_items(items: Vec<InstantItem>, hashes: &HashMap<i64, String>) -> (Vec<InstantItem>, usize) {
    let mut seen: HashSet<&str> = HashSet::new();
    let mut out = Vec::with_capacity(items.len());
    let mut removed = 0;
    for item in items {
        if let InstantItem::Document { doc_id, .. } = &item {
            if let Some(h) = hashes.get(doc_id) {
                if !seen.insert(h.as_str()) {
                    removed += 1;
                    continue;
                }
            }
        }
        out.push(item);
    }
    (out, removed)
}

/// For each shown (doc id, hash), every other indexed document with the same content (newest first).
fn other_copies(
    db: &Database,
    shown: &[(i64, String)],
    counts: &mut BTreeMap<i64, usize>,
) -> DbResult<BTreeMap<i64, Vec<DuplicateCopy>>> {
    let mut out = BTreeMap::new();
    if shown.is_empty() {
        return Ok(out);
    }
    let unique: Vec<&str> = {
        let mut set = HashSet::new();
        shown.iter().map(|(_, h)| h.as_str()).filter(|h| set.insert(*h)).collect()
    };
    let placeholders = vec!["?"; unique.len()].join(",");
    let sql = format!(
        "SELECT id, path, filename, folder_path, mtime, content_hash
         FROM documents INDEXED BY idx_documents_copies
         WHERE parse_status = 'ok' AND file_size > 0 AND content_hash IN ({placeholders})
         ORDER BY mtime DESC, id DESC"
    );
    let mut stmt = db.conn.prepare(&sql)?;
    let rows = stmt.query_map(params_from_iter(unique.iter()), |r| {
        Ok((
            DuplicateCopy {
                doc_id: r.get(0)?,
                path: r.get(1)?,
                filename: r.get(2)?,
                folder_path: r.get(3)?,
                mtime: r.get(4)?,
            },
            r.get::<_, String>(5)?,
        ))
    })?;
    // Each hash has a single representative after collapse. Count all matching rows
    // but retain only the newest locations for the menu.
    let representatives: HashMap<&str, i64> = shown.iter().map(|(id, h)| (h.as_str(), *id)).collect();
    for row in rows {
        let (copy, hash) = row?;
        let Some(&id) = representatives.get(hash.as_str()) else { continue };
        if copy.doc_id == id { continue; }
        let count = counts.entry(id).or_default();
        *count += 1;
        if *count <= MAX_COPIES_LISTED {
            out.entry(id).or_insert_with(Vec::new).push(copy);
        }
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::parser;
    use std::fs;
    use std::path::PathBuf;

    struct Fixture {
        db: Database,
        dir: PathBuf,
    }

    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.dir);
        }
    }

    /// (relative path, body) -> indexed in-memory DB; returns ids in input order.
    fn fixture(tag: &str, files: &[(&str, &str)]) -> (Fixture, Vec<i64>) {
        let dir = std::env::temp_dir().join(format!("bbama_dedupe_{tag}_{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let mut db = Database::open_in_memory().unwrap();
        let mut ids = Vec::new();
        for (rel, body) in files {
            let p = dir.join(rel);
            fs::create_dir_all(p.parent().unwrap()).unwrap();
            fs::write(&p, body).unwrap();
            let parsed = parser::markdown::parse_native_file(&p, &dir).unwrap();
            ids.push(db.upsert_parsed_document(&parsed).unwrap().doc_id);
        }
        (Fixture { db, dir }, ids)
    }

    fn req(q: &str, limit: usize) -> InstantSearchRequest {
        serde_json::from_value(serde_json::json!({ "query": q, "apps": [], "limit": limit })).unwrap()
    }

    fn shown_ids(res: &CollapsedInstantResponse) -> Vec<i64> {
        doc_ids(&res.inner.items)
    }

    const QUOTE: &str = "# 견적서 양식\n\n## 품목\n의자 2개 테이블 1개 견적 내용\n";

    #[test]
    fn counts_past_menu_limit_and_respects_hidden_folders_on_refill() {
        let paths: Vec<_> = (0..24).map(|i| format!("ledger-{i}/ledger.md")).collect();
        let files: Vec<_> = paths.iter().map(|path| (path.as_str(), QUOTE)).collect();
        let (f, _) = fixture("many", &files);
        let mut query = req("ledger", 12);
        query.include_folders = false;
        let res = instant_search_collapsed(&f.db, &query, true).unwrap();
        assert_eq!(res.inner.items.len(), 1);
        let id = shown_ids(&res)[0];
        assert_eq!(res.duplicates[&id].len(), MAX_COPIES_LISTED);
        assert_eq!(res.duplicate_counts[&id], 23);
    }

    #[test]
    fn identical_copies_collapse_into_one_row_with_other_locations() {
        let (f, ids) = fixture(
            "basic",
            &[
                ("Downloads/견적서 양식.md", QUOTE),
                ("Desktop/견적서 양식.md", QUOTE),
                ("Downloads/견적서 양식 (1).md", QUOTE),
                ("Documents/견적서 양식 수정본.md", "# 견적서 양식\n\n## 품목\n소파 1개로 바뀐 견적\n"),
            ],
        );
        let res = instant_search_collapsed(&f.db, &req("견적서 양식", 12), true).unwrap();
        let shown = shown_ids(&res);
        let copies_shown = shown.iter().filter(|id| ids[..3].contains(id)).count();
        assert_eq!(copies_shown, 1, "only one of the 3 identical copies is listed; shown={shown:?}");
        assert!(shown.contains(&ids[3]), "a different document with a similar name stays");

        let rep = *shown.iter().find(|id| ids[..3].contains(id)).unwrap();
        let others = res.duplicates.get(&rep).expect("shown copy carries the other locations");
        assert_eq!(others.len(), 2);
        assert!(others.iter().all(|c| c.doc_id != rep && ids[..3].contains(&c.doc_id)));
        assert!(!res.duplicates.contains_key(&ids[3]));
        // Newest first.
        assert!(others.windows(2).all(|w| w[0].mtime >= w[1].mtime));
    }

    #[test]
    fn shown_copy_is_the_one_upstream_ranked_first() {
        let (f, ids) = fixture("rank", &[("a/견적서 양식.md", QUOTE), ("b/견적서 양식.md", QUOTE)]);
        let plain = instant::instant_search(&f.db, &req("견적서 양식", 12)).unwrap();
        let first_plain = doc_ids(&plain.items)[0];
        let res = instant_search_collapsed(&f.db, &req("견적서 양식", 12), true).unwrap();
        assert_eq!(shown_ids(&res), vec![first_plain]);
        assert!(ids.contains(&first_plain));
    }

    #[test]
    fn toggle_off_returns_upstream_results_unchanged() {
        let (f, _ids) = fixture("off", &[("a/견적서 양식.md", QUOTE), ("b/견적서 양식.md", QUOTE)]);
        let plain = instant::instant_search(&f.db, &req("견적서 양식", 12)).unwrap();
        let res = instant_search_collapsed(&f.db, &req("견적서 양식", 12), false).unwrap();
        assert_eq!(doc_ids(&plain.items), shown_ids(&res));
        assert_eq!(shown_ids(&res).len(), 2);
        assert!(res.duplicates.is_empty());
    }

    #[test]
    fn no_duplicates_means_identical_order_to_upstream() {
        let (f, _ids) = fixture(
            "nodup",
            &[
                ("a/계약 검토.md", "# 계약 검토\n\n## 조건\n가\n"),
                ("b/계약 메모.md", "# 계약 메모\n\n## 조건\n나\n"),
                ("c/계약 일정.md", "# 계약 일정\n\n## 조건\n다\n"),
            ],
        );
        for q in ["계약", "계약 검토", "조건"] {
            let plain = instant::instant_search(&f.db, &req(q, 12)).unwrap();
            let res = instant_search_collapsed(&f.db, &req(q, 12), true).unwrap();
            assert_eq!(doc_ids(&plain.items), shown_ids(&res), "query {q}");
            assert!(res.duplicates.is_empty());
        }
    }

    #[test]
    fn freed_rows_are_refilled_from_further_down_the_ranking() {
        // limit 2: two identical copies would take both rows; after collapsing, the next document fills in.
        let (f, ids) = fixture(
            "refill",
            &[
                ("x/견적서 양식.md", QUOTE),
                ("y/견적서 양식.md", QUOTE),
                ("z/견적서 다른 양식.md", "# 견적서 다른 양식\n\n## 품목\n책상 견적\n"),
            ],
        );
        let plain = instant::instant_search(&f.db, &req("견적서 양식", 2)).unwrap();
        let plain_ids = doc_ids(&plain.items);
        assert_eq!(plain_ids.len(), 2);
        let res = instant_search_collapsed(&f.db, &req("견적서 양식", 2), true).unwrap();
        let shown = shown_ids(&res);
        assert_eq!(shown.len(), 2, "freed row refilled; shown={shown:?}");
        assert_eq!(shown[0], plain_ids[0], "top row unchanged");
        assert!(shown.contains(&ids[2]));
    }

    #[test]
    fn dataless_placeholders_and_empty_files_are_never_merged() {
        let (f, ids) = fixture(
            "dataless",
            &[("od/정산 리스트.md", "# 정산 리스트\n\n## 내역\nA\n"), ("od2/정산 리스트.md", "# 정산 리스트\n\n## 내역\nB\n")],
        );
        // Simulate two online-only placeholders that happen to share a fingerprint string.
        f.db.conn
            .execute("UPDATE documents SET content_hash = 'dataless:same' WHERE id IN (?1, ?2)", [ids[0], ids[1]])
            .unwrap();
        let res = instant_search_collapsed(&f.db, &req("정산 리스트", 12), true).unwrap();
        assert_eq!(shown_ids(&res).len(), 2);
        assert!(res.duplicates.is_empty());

        // Empty files share the BLAKE3 of "" but are unrelated.
        f.db.conn
            .execute("UPDATE documents SET content_hash = 'samehash', file_size = 0 WHERE id IN (?1, ?2)", [ids[0], ids[1]])
            .unwrap();
        let res = instant_search_collapsed(&f.db, &req("정산 리스트", 12), true).unwrap();
        assert_eq!(shown_ids(&res).len(), 2);
        assert!(res.duplicates.is_empty());
    }

    #[test]
    fn copies_outside_the_result_list_are_still_counted() {
        // The second copy has a filename that does not match the query, so it is not in the results,
        // but it is the same file and must appear as another location.
        let (f, ids) = fixture("outside", &[("a/견적서 양식.md", QUOTE), ("backup/old_copy.md", QUOTE)]);
        let res = instant_search_collapsed(&f.db, &req("견적서 양식", 12), true).unwrap();
        let shown = shown_ids(&res);
        let rep = shown[0];
        let others = res.duplicates.get(&rep).expect("copy listed");
        assert_eq!(others.len(), 1);
        assert_eq!(others[0].doc_id, if rep == ids[0] { ids[1] } else { ids[0] });
    }

    #[test]
    fn request_option_defaults_to_on_and_json_shape_is_backward_compatible() {
        assert!(collapse_requested(r#"{"query":"a","apps":[],"limit":12}"#));
        assert!(collapse_requested(r#"{"query":"a","collapse_duplicates":true}"#));
        assert!(!collapse_requested(r#"{"query":"a","collapse_duplicates":false}"#));
        assert!(collapse_requested("not json"));

        let inner: InstantSearchResponse =
            serde_json::from_value(serde_json::json!({ "items": [], "suggest_ai": false, "elapsed_ms": 1.0 })).unwrap();
        let empty = CollapsedInstantResponse { inner, duplicates: BTreeMap::new(), duplicate_counts: BTreeMap::new() };
        let v = serde_json::to_value(&empty).unwrap();
        assert!(v.get("items").is_some() && v.get("suggest_ai").is_some() && v.get("elapsed_ms").is_some());
        assert!(v.get("duplicates").is_none(), "omitted when nothing collapsed");

        let mut dup = BTreeMap::new();
        dup.insert(7, vec![DuplicateCopy { doc_id: 9, path: "/p".into(), filename: "f".into(), folder_path: "d".into(), mtime: 2.0 }]);
        let full = CollapsedInstantResponse { inner: empty.inner.clone(), duplicates: dup, duplicate_counts: BTreeMap::from([(7, 1)]) };
        let v = serde_json::to_value(&full).unwrap();
        assert_eq!(v["duplicates"]["7"][0]["doc_id"], 9);
        assert_eq!(v["duplicate_counts"]["7"], 1);
    }

    #[test]
    fn collapse_items_keeps_apps_and_order() {
        let doc = |id: i64| InstantItem::Document {
            doc_id: id,
            path: format!("/{id}"),
            filename: String::new(),
            folder_path: String::new(),
            ext: "md".into(),
            mtime: 0.0,
            summary: None,
            snippet: None,
            score: 0.0,
        };
        let app = InstantItem::App { name: "A".into(), display_name: "A".into(), path: "/A.app".into(), bundle_id: String::new(), score: 1.0 };
        let mut h = HashMap::new();
        h.insert(1, "x".to_string());
        h.insert(2, "x".to_string());
        h.insert(3, "y".to_string());
        let (out, removed) = collapse_items(vec![doc(1), app, doc(2), doc(3), doc(4)], &h);
        assert_eq!(removed, 1);
        let kinds: Vec<String> = out
            .iter()
            .map(|i| match i {
                InstantItem::Document { doc_id, .. } => doc_id.to_string(),
                _ => "app".into(),
            })
            .collect();
        assert_eq!(kinds, vec!["1", "app", "3", "4"]);
    }
}
