use rusqlite::{OptionalExtension, params};
use std::collections::BTreeSet;

use crate::search::ai_privacy::{Exclusions, truncate_chars_whole_numbers as truncate_chars};
use crate::db::{Database, DbResult, format_unix_date, graph, now_unix};
use crate::models::{
    AiCacheLookupResponse, AiCacheStoreRequest, AiCandidatesResponse, AiMatchEntry, InstantItem,
};
use crate::search::instant::{extract_query_tokens, search_documents_hybrid};

const FULL_CATALOG_THRESHOLD: i64 = 400;
const MAX_AI_CACHE_ENTRIES: i64 = 500;

/// Normalize natural-language query for deterministic local AI search cache keys.
pub fn normalize_ai_query(query: &str) -> String {
    let mut s = crate::search::hangul::normalize_hangul_nfc(query.trim()).to_lowercase();
    for tail in ["뭐더라", "뭐였지", "어디있지", "어디있더라", "찾아줘", "?", "~", "!"] {
        s = s.replace(tail, " ");
    }
    s.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn compute_cache_key(norm_query: &str, provider: &str, model: &str, catalog_version: i64) -> String {
    let raw = format!("{}|{}|{}|{}", norm_query, provider, model, catalog_version);
    blake3::hash(raw.as_bytes()).to_hex().to_string()
}

pub fn lookup_ai_cache(
    db: &Database,
    query: &str,
    provider: &str,
    model: &str,
) -> DbResult<AiCacheLookupResponse> {
    let catalog_version = db.catalog_version()?;
    let norm_query = normalize_ai_query(query);
    if norm_query.is_empty() {
        return Ok(AiCacheLookupResponse {
            hit: false,
            catalog_version,
            matches: vec![],
        });
    }

    let key = compute_cache_key(&norm_query, provider, model, catalog_version);
    let cached: Option<String> = db
        .conn
        .query_row(
            "SELECT response_json FROM ai_search_cache WHERE cache_key = ?1",
            params![key],
            |r| r.get(0),
        )
        .optional()?;

    if let Some(json) = cached {
        let now = now_unix();
        db.conn.execute(
            "UPDATE ai_search_cache SET hit_count = hit_count + 1, last_hit_at = ?1 WHERE cache_key = ?2",
            params![now, key],
        )?;
        db.bump_meta_i64("ai_cache_total_hits", 1)?;
        let matches: Vec<AiMatchEntry> = serde_json::from_str(&json).unwrap_or_default();
        return Ok(AiCacheLookupResponse {
            hit: true,
            catalog_version,
            matches,
        });
    }

    Ok(AiCacheLookupResponse {
        hit: false,
        catalog_version,
        matches: vec![],
    })
}

pub fn store_ai_cache(db: &Database, req: &AiCacheStoreRequest) -> DbResult<()> {
    let catalog_version = db.catalog_version()?;
    let norm_query = normalize_ai_query(&req.query);
    if norm_query.is_empty() {
        return Ok(());
    }
    let key = compute_cache_key(&norm_query, &req.provider, &req.model, catalog_version);
    let response_json = serde_json::to_string(&req.matches)?;
    let now = now_unix();

    db.conn.execute(
        "INSERT INTO ai_search_cache (
            cache_key, norm_query, provider, model, catalog_version,
            response_json, hit_count, created_at, last_hit_at
        ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, 0, ?7, ?7)
        ON CONFLICT(cache_key) DO UPDATE SET
            response_json = excluded.response_json,
            last_hit_at = excluded.last_hit_at",
        params![
            key,
            norm_query,
            req.provider,
            req.model,
            catalog_version,
            response_json,
            now,
        ],
    )?;

    // Enforce LRU cap (500 entries)
    db.conn.execute(
        "DELETE FROM ai_search_cache
         WHERE cache_key IN (
             SELECT cache_key FROM ai_search_cache
             ORDER BY last_hit_at DESC
             LIMIT -1 OFFSET ?1
         )",
        params![MAX_AI_CACHE_ENTRIES],
    )?;

    Ok(())
}

pub fn clear_ai_cache(db: &Database) -> DbResult<()> {
    db.conn.execute("DELETE FROM ai_search_cache", [])?;
    Ok(())
}

/// Build a Prompt-Cache-friendly (`doc_id ASC` stably sorted!) compact catalog for natural-language AI ranking.
/// Documents under `excluded_dirs` are left out of the catalog and the hint id lists entirely.
/// Catalog fields are truncated without splitting numbers, so no partial ID reaches the prompt.
pub fn collect_ai_candidates(
    db: &Database,
    query: &str,
    max_candidates: usize,
    excluded_dirs: &[String],
) -> DbResult<AiCandidatesResponse> {
    let catalog_version = db.catalog_version()?;
    let mut excluded_dirs = Exclusions::new(excluded_dirs);
    let mut excluded_ids: BTreeSet<i64> = BTreeSet::new();
    if !excluded_dirs.is_empty() {
        let mut stmt = db
            .conn
            .prepare("SELECT id, path FROM ai_documents WHERE parse_status = 'ok'")?;
        let rows = stmt.query_map([], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?)))?;
        for r in rows {
            let (id, path) = r?;
            if excluded_dirs.excludes(&path) {
                excluded_ids.insert(id);
            }
        }
    }
    let all_ok_docs: i64 = db.conn.query_row(
        "SELECT COUNT(*) FROM ai_documents WHERE parse_status = 'ok'",
        [],
        |r| r.get(0),
    )?;
    let total_docs = all_ok_docs - excluded_ids.len() as i64;
    let today_date = format_unix_date(now_unix());

    if total_docs == 0 {
        return Ok(AiCandidatesResponse {
            catalog_version,
            total_docs: 0,
            is_full_catalog: true,
            today_date,
            stable_catalog_text: String::new(),
            fts_hint_doc_ids: vec![],
            graph_hint_doc_ids: vec![],
            candidate_ids: vec![],
            candidate_count: 0,
        });
    }

    // FTS5 + Graph hints (always computed so AI receives them in the dynamic tail block)
    let fts_hits = search_documents_hybrid(db, query, 20)?;
    let fts_hint_doc_ids: Vec<i64> = fts_hits
        .iter()
        .filter_map(|(_, item)| match item {
            InstantItem::Document { doc_id, .. } => Some(*doc_id),
            _ => None,
        })
        .filter(|id| !excluded_ids.contains(id))
        .collect();

    let tokens = extract_query_tokens(query);
    let graph_hint_doc_ids: Vec<i64> = graph::find_graph_candidate_docs(db, &tokens, 15)?
        .into_iter()
        .map(|(id, _)| id)
        .filter(|id| !excluded_ids.contains(id))
        .collect();

    let is_full_catalog = total_docs <= FULL_CATALOG_THRESHOLD;

    // Crucial for Claude/Codex Prompt Caching:
    // Always sort catalog lines deterministically by `doc_id ASC` so the prefix stays byte-identical across queries!
    let mut selected_ids: BTreeSet<i64> = BTreeSet::new();

    if is_full_catalog {
        let mut stmt = db.conn.prepare(
            "SELECT id FROM ai_documents WHERE parse_status = 'ok' ORDER BY id ASC",
        )?;
        let rows = stmt.query_map([], |r| r.get::<_, i64>(0))?;
        for r in rows {
            let id = r?;
            if !excluded_ids.contains(&id) {
                selected_ids.insert(id);
            }
        }
    } else {
        for id in &fts_hint_doc_ids {
            selected_ids.insert(*id);
        }
        for id in &graph_hint_doc_ids {
            selected_ids.insert(*id);
        }
        // Supplement with recently modified / opened documents up to max_candidates
        let cap = max_candidates.clamp(20, 120);
        let mut stmt = db.conn.prepare(
            "SELECT id FROM ai_documents WHERE parse_status = 'ok'
             ORDER BY COALESCE(last_opened_at, mtime) DESC
             LIMIT ?1",
        )?;
        let fetch = (cap + excluded_ids.len()) as i64;
        let rows = stmt.query_map(params![fetch], |r| r.get::<_, i64>(0))?;
        for r in rows {
            if selected_ids.len() >= cap {
                break;
            }
            let id = r?;
            if !excluded_ids.contains(&id) {
                selected_ids.insert(id);
            }
        }
    }

    let mut lines = Vec::with_capacity(selected_ids.len());
    let mut detail_stmt = db.conn.prepare(
        "SELECT d.id, d.filename, d.folder_path, d.mtime,
                COALESCE(d.toc_text, ''), COALESCE(d.preview_text, ''),
                COALESCE(mc.one_line_summary, ''), COALESCE(mc.colloquial_tags, ''),
                COALESCE(mc.doc_type, ''), COALESCE(mc.period_hint, '')
         FROM ai_documents d
         LEFT JOIN memory_cards mc ON mc.doc_id = d.id
         WHERE d.id = ?1",
    )?;

    let mut included = BTreeSet::new();
    for doc_id in &selected_ids {
        if let Ok(line) = detail_stmt.query_row(params![doc_id], |r| {
            let id: i64 = r.get(0)?;
            let filename: String = r.get(1)?;
            let folder: String = r.get(2)?;
            let mtime: f64 = r.get(3)?;
            let toc: String = r.get(4)?;
            let preview: String = r.get(5)?;
            let summary: String = r.get(6)?;
            let tags: String = r.get(7)?;
            let doc_type: String = r.get(8)?;
            let period: String = r.get(9)?;

            let date = format_unix_date(mtime);
            let mut parts = vec![format!("[{}] {} | {} | {}", id, filename, folder, date)];
            if !doc_type.is_empty() {
                parts.push(format!("유형:{}", doc_type));
            }
            if !period.is_empty() {
                parts.push(format!("시기:{}", period));
            }
            if !summary.is_empty() {
                parts.push(format!("요약:{}", truncate_chars(&summary, 90)));
            } else if !preview.is_empty() {
                let clean = preview.replace('\n', " ");
                parts.push(format!("발췌:{}", truncate_chars(&clean, 80)));
            }
            if !tags.is_empty() {
                parts.push(format!("태그:{}", truncate_chars(&tags, 70)));
            }
            if !toc.is_empty() {
                parts.push(format!("목차:{}", truncate_chars(&toc, 70)));
            }
            Ok(parts.join(" | "))
        }) {
            included.insert(*doc_id);
            lines.push(line);
        }
    }

    Ok(AiCandidatesResponse {
        catalog_version,
        total_docs,
        is_full_catalog,
        today_date,
        stable_catalog_text: lines.join("\n"),
        fts_hint_doc_ids: fts_hint_doc_ids.into_iter().filter(|id| included.contains(id)).collect(),
        graph_hint_doc_ids: graph_hint_doc_ids.into_iter().filter(|id| included.contains(id)).collect(),
        candidate_ids: included.into_iter().collect(),
        candidate_count: lines.len(),
    })
}
