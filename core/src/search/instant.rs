use rusqlite::params;
use std::collections::HashMap;
use std::time::Instant;

use crate::db::{Database, DbResult, graph};
use crate::models::{InstantItem, InstantSearchRequest, InstantSearchResponse};
use crate::search::{calculator, filters, hangul};

/// Flat bonus for a document that contains the whole multi-token query as one exact string.
const PHRASE_MATCH_BONUS: f64 = 600.0;

/// Folder rows (`kind: "folder"`) mixed into the instant results.
pub mod folders;

#[derive(Default)]
pub(crate) struct FilenameCache {
    revision: Option<i64>,
    entries: Vec<(i64, hangul::CachedName, String)>,
}

pub fn instant_search(
    db: &Database,
    req: &InstantSearchRequest,
) -> DbResult<InstantSearchResponse> {
    let started = Instant::now();
    let normalized_query = hangul::normalize_hangul_nfc(req.query.trim());
    // Date / folder filters (`최근7일`, `폴더:위탁`) take a separate document-only path. Korean type keys
    // (`엑셀:`) are rewritten into extension words for the filter below; other queries are untouched.
    let parsed = filters::parse(&normalized_query, req.utc_offset_secs.unwrap_or(0), crate::db::now_unix());
    // A complete date expression can also start with a standalone filter token (오늘 + 1일).
    if parsed.is_active() && crate::search::dates::evaluate(&normalized_query).is_empty() {
        return filters::filtered_search(db, &parsed, req.limit.clamp(1, 30), started);
    }
    let normalized_query = parsed.rewritten.unwrap_or(normalized_query);
    let (exts, rest_query) = split_ext_filters(&normalized_query);
    let query = rest_query.as_str();
    let limit = req.limit.clamp(1, 30);

    if !exts.is_empty() && query.is_empty() {
        // Filter words only (`.pdf`): newest documents with those extensions.
        return Ok(InstantSearchResponse {
            items: recent_documents_by_ext(db, &exts, limit)?,
            filters: Vec::new(),
            suggest_ai: false,
            elapsed_ms: started.elapsed().as_secs_f64() * 1000.0,
        });
    }

    if query.is_empty() {
        // Show recently opened / modified documents when query is empty
        let recent = recent_documents(db, limit.min(8))?;
        return Ok(InstantSearchResponse {
            items: recent,
            filters: Vec::new(),
            suggest_ai: false,
            elapsed_ms: started.elapsed().as_secs_f64() * 1000.0,
        });
    }

    let mut items: Vec<(f64, InstantItem)> = Vec::new();

    // 0. Korean money helpers (부가세 split/gross-up, 한글 금액, 1억2천-style units) as calculator rows.
    //    Like the calculator, hidden while an extension filter is present (documents only).
    if exts.is_empty() {
        for (idx, (expression, result)) in crate::search::money::evaluate(query).into_iter().enumerate() {
            let score = 2000.0 - idx as f64 * 0.01;
            items.push((score, InstantItem::Calculator { expression, result, score }));
        }
    }

    // 1. Calculator (documents only when an extension filter is present)
    let calc = if exts.is_empty() {
        calculator::evaluate_expression(query)
    } else {
        None
    };
    if let Some(res) = calc {
        items.push((
            2000.0,
            InstantItem::Calculator {
                expression: query.to_string(),
                result: res,
                score: 2000.0,
            },
        ));
    }

    // 1b. Date calculator (오늘+45일, 12/30까지, +10영업일) as calculator rows.
    if exts.is_empty() {
        for (idx, (expression, result)) in crate::search::dates::evaluate(query).into_iter().enumerate() {
            let score = 1999.0 - idx as f64 * 0.01;
            items.push((score, InstantItem::Calculator { expression, result, score }));
        }
    }

    // 1c. Unit conversion (1200mm, 32인치, 30평, 1200x600x750mm, 1200mm to inch) as 「단위 변환」 rows (Enter copies).
    if exts.is_empty() {
        for (idx, (expression, result)) in crate::search::units::evaluate(query).into_iter().enumerate() {
            let score = 1998.0 - idx as f64 * 0.01;
            items.push((score, InstantItem::Tool { tool: "unit_convert".into(), expression, result, score }));
        }
    }

    // 2. App launcher fuzzy matching (including Korean choseong)
    let apps: &[crate::models::AppEntryInput] = if exts.is_empty() { &req.apps } else { &[] };
    for app in apps {
        let name_score = hangul::fuzzy_score(query, &app.name);
        let loc_score = app
            .localized_name
            .as_deref()
            .and_then(|ln| hangul::fuzzy_score(query, ln));
        if let Some(base) = max_opt(name_score, loc_score) {
            let frecency_boost = ((app.launch_count.max(0) as f64) + 1.0).ln() * 25.0;
            let score = base + frecency_boost + 100.0; // slight preference for apps on short queries
            let display_name = app
                .localized_name
                .clone()
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| app.name.clone());
            items.push((
                score,
                InstantItem::App {
                    name: app.name.clone(),
                    display_name,
                    path: app.path.clone(),
                    bundle_id: app.bundle_id.clone(),
                    score,
                },
            ));
        }
    }

    // 2b. Folders holding indexed documents, at most a few rows (search::folders).
    //     Like apps and the calculator, hidden while an extension filter is present.
    if req.include_folders && exts.is_empty() {
        items.extend(folders::folder_rows(db, query)?);
    }

    // 3. Document search: FTS5 trigrams, two-character indexes and graph boost
    let doc_hits = search_documents_hybrid_filtered(db, query, limit, &exts)?;
    for (score, item) in doc_hits {
        items.push((score, item));
    }

    items.sort_by(|a, b| b.0.partial_cmp(&a.0).unwrap_or(std::cmp::Ordering::Equal));
    items.truncate(limit);

    // 3b. 한/영 오타 변환 (dkssudgktpdy -> 안녕하세요, ㅗ디ㅣㅐ -> hello) as 「한/영 변환」 rows (Enter copies).
    //     Detected typos go below a strong match (score >= 400) so Enter keeps opening it; with only
    //     weak matches (a stray content hit) the conversion is what the user meant and goes first.
    //     `한영 …` / `ko …` asks for the conversion explicitly and always puts it first.
    if exts.is_empty() {
        let typo_rows = hangul::typo::evaluate(query);
        if !typo_rows.is_empty() {
            let strong_hit = items.iter().any(|(score, item)| {
                *score >= 400.0 && !matches!(item, InstantItem::Calculator { .. } | InstantItem::Tool { .. })
            });
            let forced = hangul::typo::is_forced(query) || !strong_hit;
            // Reserve a spot at the bottom unless it would displace the best strong match.
            let keep = limit.saturating_sub(typo_rows.len()).max(usize::from(!forced));
            items.truncate(keep);
            for (expression, result) in typo_rows {
                let score = if forced { 2001.0 } else { 0.0 };
                let row = (score, InstantItem::Tool { tool: "hangul_typo".into(), expression, result, score });
                if forced { items.insert(0, row) } else { items.push(row) }
            }
            items.truncate(limit);
        }
    }

    let final_items: Vec<InstantItem> = items.into_iter().map(|(_, item)| item).collect();
    let word_count = query.split_whitespace().count();
    let has_strong_doc_hit = final_items.iter().any(|it| match it {
        InstantItem::Document { score, .. } => *score >= 400.0,
        _ => false,
    });
    let suggest_ai =
        (final_items.is_empty() && query.chars().count() >= 3) || (word_count >= 2 && !has_strong_doc_hit);

    Ok(InstantSearchResponse {
        items: final_items,
        filters: Vec::new(),
        suggest_ai,
        elapsed_ms: started.elapsed().as_secs_f64() * 1000.0,
    })
}

fn recent_documents(db: &Database, limit: usize) -> DbResult<Vec<InstantItem>> {
    let mut stmt = db.conn.prepare(
        "SELECT d.id, d.path, d.filename, d.folder_path, d.ext, d.mtime,
                mc.one_line_summary, d.preview_text
         FROM documents d INDEXED BY idx_documents_recent
         LEFT JOIN memory_cards mc ON mc.doc_id = d.id
         WHERE d.parse_status = 'ok'
         ORDER BY COALESCE(d.last_opened_at, 0) DESC, d.mtime DESC
         LIMIT ?1",
    )?;
    let rows = stmt.query_map(params![limit as i64], |r| {
        Ok(InstantItem::Document {
            doc_id: r.get(0)?,
            path: r.get(1)?,
            filename: r.get(2)?,
            folder_path: r.get(3)?,
            ext: r.get(4)?,
            mtime: r.get(5)?,
            summary: r.get(6)?,
            snippet: r.get(7)?,
            score: 100.0,
        })
    })?;
    let mut out = Vec::new();
    for r in rows {
        out.push(r?);
    }
    Ok(out)
}

/// Most recently modified documents whose extension is in `exts` (already validated by `split_ext_filters`).
fn recent_documents_by_ext(db: &Database, exts: &[String], limit: usize) -> DbResult<Vec<InstantItem>> {
    let sql = format!(
        "SELECT d.id, d.path, d.filename, d.folder_path, d.ext, d.mtime,
                mc.one_line_summary, d.preview_text
         FROM documents d
         LEFT JOIN memory_cards mc ON mc.doc_id = d.id
         WHERE d.parse_status = 'ok' AND d.ext IN ({})
         ORDER BY d.mtime DESC, d.id DESC
         LIMIT ?1",
        ext_in_list(exts)
    );
    let mut stmt = db.conn.prepare(&sql)?;
    let rows = stmt.query_map(params![limit as i64], |r| {
        Ok(InstantItem::Document {
            doc_id: r.get(0)?,
            path: r.get(1)?,
            filename: r.get(2)?,
            folder_path: r.get(3)?,
            ext: r.get(4)?,
            mtime: r.get(5)?,
            summary: r.get(6)?,
            snippet: r.get(7)?,
            score: 100.0,
        })
    })?;
    let mut out = Vec::new();
    for r in rows {
        out.push(r?);
    }
    Ok(out)
}

/// SQL list body for `ext IN (...)`. Safe to inline: `split_ext_filters` only yields 1-10 ASCII alphanumerics,
/// and anything else is dropped here as a second line of defence.
fn ext_in_list(exts: &[String]) -> String {
    exts.iter()
        .filter(|e| is_valid_ext(e))
        .map(|e| format!("'{e}'"))
        .collect::<Vec<_>>()
        .join(",")
}

/// 1-10 ASCII alphanumerics with at least one letter: `.mp3` / `.7z` are extensions, `.5` is a number.
fn is_valid_ext(ext: &str) -> bool {
    (1..=10).contains(&ext.len())
        && ext.bytes().all(|b| b.is_ascii_alphanumeric())
        && ext.bytes().any(|b| b.is_ascii_alphabetic())
}

/// Separates extension-filter words from the search text.
///
/// A whitespace-separated word is a filter when it is `.<ext>` or `ext:<ext>` (prefix and ext case-insensitive,
/// ext = 1-10 ASCII alphanumerics). Returns the lowercased, de-duplicated extensions (first-seen order) and the
/// remaining words joined by single spaces. Dots inside a longer token (`img.shields.io`) never form a filter.
pub fn split_ext_filters(query: &str) -> (Vec<String>, String) {
    let mut exts: Vec<String> = Vec::new();
    let mut rest: Vec<&str> = Vec::new();
    for word in query.split_whitespace() {
        let lower = word.to_ascii_lowercase();
        let candidate = lower
            .strip_prefix("ext:")
            .or_else(|| lower.strip_prefix('.'))
            .filter(|e| is_valid_ext(e));
        match candidate {
            Some(ext) => {
                if !exts.iter().any(|e| e == ext) {
                    exts.push(ext.to_string());
                }
            }
            None => rest.push(word),
        }
    }
    (exts, rest.join(" "))
}

pub fn search_documents_hybrid(
    db: &Database,
    query: &str,
    limit: usize,
) -> DbResult<Vec<(f64, InstantItem)>> {
    search_documents_hybrid_filtered(db, query, limit, &[])
}

/// `search_documents_hybrid` restricted to documents whose `ext` is in `exts` (empty = no restriction).
/// The restriction is applied inside every candidate query so per-stage LIMITs never starve the filtered set.
pub fn search_documents_hybrid_filtered(
    db: &Database,
    query: &str,
    limit: usize,
    exts: &[String],
) -> DbResult<Vec<(f64, InstantItem)>> {
    search_with_hints(db, query, limit, exts, &mut Vec::new())
}

pub(super) fn search_with_hints(
    db: &Database,
    query: &str,
    limit: usize,
    exts: &[String],
    graph_hints: &mut Vec<i64>,
) -> DbResult<Vec<(f64, InstantItem)>> {
    let ext_list = ext_in_list(exts);
    let filtered = !ext_list.is_empty();
    // Clause fragments; empty strings when no filter, so the unfiltered SQL stays byte-identical in effect.
    let fts_ext = if filtered {
        format!("AND rowid IN (SELECT id FROM documents WHERE ext IN ({ext_list}))")
    } else {
        String::new()
    };
    let d_ext = if filtered {
        format!("AND d.ext IN ({ext_list})")
    } else {
        String::new()
    };
    let plain_ext = if filtered {
        format!("AND ext IN ({ext_list})")
    } else {
        String::new()
    };

    let query = hangul::normalize_hangul_nfc(query);
    let query = query.as_str();
    let tokens = extract_query_tokens(query);
    if tokens.is_empty() {
        return Ok(vec![]);
    }

    let mut scores: HashMap<i64, f64> = HashMap::new();

    // 3a. Trigram BM25. The legacy unindexed doc_id consumed the first
    // weight. Keep the same weights for the seven remaining text columns.
    let fts_tokens: Vec<String> = tokens
        .iter()
        .filter(|t| t.chars().count() >= 3)
        .map(|t| format!("\"{}\"", t.replace('"', "")))
        .collect();

    if !fts_tokens.is_empty() {
        let fts_query = fts_tokens.join(" OR ");
        // bm25 returns negative values (more negative = better match)
        let mut stmt = db.conn.prepare(&format!(
            "SELECT rowid,
                    -bm25(docs_fts, 6.0, 5.0, 8.0, 8.0, 6.0, 1.5, 1.0) AS rank
             FROM docs_fts
             WHERE docs_fts MATCH ?1 {fts_ext}
             ORDER BY rank DESC
             LIMIT ?2"
        ))?;
        if let Ok(rows) = stmt.query_map(params![fts_query, (limit * 3) as i64], |r| {
            Ok((r.get::<_, i64>(0)?, r.get::<_, f64>(1)?))
        }) {
            for row in rows.flatten() {
                let (doc_id, rank) = row;
                let normalized = (rank.abs() * 40.0).clamp(100.0, 750.0);
                *scores.entry(doc_id).or_insert(0.0) += normalized;
            }
        }
    }

    // 3a'. Whole-query phrase: when the query was split into several tokens (whitespace or punctuation),
    // a document containing the exact query string must outrank documents that only contain fragments.
    // Trigram FTS treats the quoted phrase as a case-insensitive substring over every column.
    let phrase = query.trim();
    let is_single_identical_token = tokens.len() == 1 && tokens[0] == phrase;
    if phrase.chars().count() >= 3 && !is_single_identical_token {
        let fts_phrase = format!("\"{}\"", phrase.replace('"', ""));
        let mut stmt = db.conn.prepare(&format!(
            "SELECT rowid
             FROM docs_fts
             WHERE docs_fts MATCH ?1 {fts_ext}
             ORDER BY bm25(docs_fts, 6.0, 5.0, 8.0, 8.0, 6.0, 1.5, 1.0)
             LIMIT ?2"
        ))?;
        if let Ok(rows) = stmt.query_map(params![fts_phrase, (limit * 3).max(50) as i64], |r| {
            r.get::<_, i64>(0)
        }) {
            for doc_id in rows.flatten() {
                *scores.entry(doc_id).or_insert(0.0) += PHRASE_MATCH_BONUS;
            }
        }
    }

    // 3b. Filename, folder, outline and summary boosts.
    let metadata_sql = |narrow: &str| format!(
        "SELECT d.id, d.filename, d.folder_path, COALESCE(mc.one_line_summary, ''), COALESCE(mc.colloquial_tags, '')
         FROM documents d
         LEFT JOIN memory_cards mc ON mc.doc_id = d.id
         WHERE d.parse_status = 'ok' {d_ext} {narrow}
           AND (
             LOWER(d.filename) LIKE ?1
             OR LOWER(d.folder_path) LIKE ?1
             OR LOWER(COALESCE(d.toc_text, '')) LIKE ?1
             OR LOWER(COALESCE(mc.one_line_summary, '')) LIKE ?1
             OR LOWER(COALESCE(mc.colloquial_tags, '')) LIKE ?1
           )
         LIMIT 40"
    );
    // Use the inverted indexes to find possible hits, then recheck LIKE
    // for identical boost semantics. Wildcard patterns still use the scan.
    for token in &tokens {
        let lower = token.to_lowercase();
        let mut args = vec![format!("%{lower}%")];
        let narrow = if lower.contains(['%', '_', '"', '\0']) {
            ""
        } else if lower.chars().count() == 2 {
            args.push(crate::db::pairs::bounds(&lower).0);
            "AND d.id IN (SELECT rowid FROM metadata_pairs WHERE metadata_pairs MATCH ?2)"
        } else {
            args.push(format!(
                r#"{{filename folder_path toc_text one_line_summary colloquial_tags}} : "{lower}""#
            ));
            "AND d.id IN (SELECT rowid FROM docs_fts WHERE docs_fts MATCH ?2)"
        };
        let mut like_stmt = db.conn.prepare_cached(&metadata_sql(narrow))?;
        let rows = like_stmt.query_map(rusqlite::params_from_iter(&args), |r| {
            Ok((
                r.get::<_, i64>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, String>(3)?,
                r.get::<_, String>(4)?,
            ))
        })?;
        for row in rows {
            let (doc_id, fname, fpath, summary, tags) = row?;
            let mut boost = 120.0;
            if fname.to_lowercase().contains(&lower) {
                boost += 260.0;
            }
            if summary.to_lowercase().contains(&lower) || tags.to_lowercase().contains(&lower) {
                boost += 180.0;
            }
            if fpath.to_lowercase().contains(&lower) {
                boost += 100.0;
            }
            *scores.entry(doc_id).or_insert(0.0) += boost;
        }
    }

    // 3b'. Standalone two-character words, ranked by original frequency
    // and recency, including all copies of a shared section set.
    let standalone = standalone_tokens(query);
    for token in tokens
        .iter()
        .filter(|t| t.chars().count() == 2 && standalone.contains(t))
    {
        let (lo, hi, case) = crate::db::pairs::bounds(token);
        // Keep hits outermost. SQLite otherwise re-evaluates the vocabulary
        // range once per document on some builds.
        let mut stmt = db.conn.prepare_cached(&format!(
            "WITH hits AS (
               SELECT doc AS set_id,
                 MAX(CASE WHEN substr(term,12,1)=?3 THEN CAST(substr(term,13) AS INTEGER) ELSE 0 END) AS n
               FROM pair_vocab WHERE term>=?1 AND term<?2 GROUP BY doc
             )
             SELECT d.id, hits.n FROM hits
             CROSS JOIN document_sections m ON m.set_id=hits.set_id
             CROSS JOIN documents d ON d.id=m.doc_id
             WHERE d.parse_status='ok' {d_ext}
             ORDER BY hits.n DESC,d.mtime DESC,d.id LIMIT 40"
        ))?;
        let rows = stmt.query_map(params![lo, hi, case], |r| {
            Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?))
        })?;
        for row in rows {
            let (id, count) = row?;
            *scores.entry(id).or_insert(0.0) += 80.0 + (count.max(1) as f64 * 10.0).min(100.0);
        }
    }

    // 3c. Only materialize filename decompositions when first needed.
    let chars: Vec<char> = query.chars().filter(|c| !c.is_whitespace()).collect();
    if !chars.is_empty() && chars.iter().all(|c| hangul::is_choseong_char(*c)) {
        let mut names = db.filenames.borrow_mut();
        let revision = db.catalog_version()?;
        if names.revision != Some(revision) {
            let mut stmt = db.conn.prepare(
                "SELECT id, filename, ext FROM documents WHERE parse_status='ok'"
            )?;
            names.entries = stmt
                .query_map([], |r| {
                    Ok((
                        r.get(0)?,
                        hangul::CachedName::new(&r.get::<_, String>(1)?),
                        r.get(2)?,
                    ))
                })?
                .collect::<Result<_, _>>()?;
            names.revision = Some(revision);
        }
        let compact: String = chars.iter().collect();
        for (id, name, ext) in &names.entries {
            if (!filtered || exts.contains(ext))
                && let Some(score) = name.choseong_score(query.trim(), &compact, &chars)
            {
                *scores.entry(*id).or_insert(0.0) += score * 0.8;
            }
        }
    }

    // 3d. Graph boost
    let mut ext_check = if filtered {
        Some(db.conn.prepare(&format!(
            "SELECT 1 FROM documents WHERE id = ?1 {plain_ext}"
        ))?)
    } else {
        None
    };
    for (doc_id, gscore) in graph::find_graph_candidate_docs(db, &tokens, 25)? {
        graph_hints.push(doc_id);
        if let Some(stmt) = ext_check.as_mut()
            && !stmt.exists(params![doc_id])?
        {
            continue;
        }
        *scores.entry(doc_id).or_insert(0.0) += gscore * 80.0;
    }

    if scores.is_empty() {
        return Ok(vec![]);
    }

    // Equal scores are common (the FTS score is clamped), and HashMap iteration order is random per call.
    // Tie-break by mtime desc, then doc_id desc, so results are stable across calls and truncation is deterministic.
    let mut mtime_stmt = db
        .conn
        .prepare("SELECT mtime FROM documents WHERE id = ?1")?;
    let mut mtimes: HashMap<i64, f64> = HashMap::with_capacity(scores.len());
    for id in scores.keys() {
        let m = mtime_stmt
            .query_row(params![id], |r| r.get::<_, f64>(0))
            .unwrap_or(0.0);
        mtimes.insert(*id, m);
    }
    let mut ranked_ids: Vec<(i64, f64)> = scores.into_iter().collect();
    ranked_ids.sort_by(|a, b| {
        b.1.partial_cmp(&a.1)
            .unwrap_or(std::cmp::Ordering::Equal)
            .then_with(|| {
                let (ma, mb) = (mtimes[&a.0], mtimes[&b.0]);
                mb.partial_cmp(&ma).unwrap_or(std::cmp::Ordering::Equal)
            })
            .then_with(|| b.0.cmp(&a.0))
    });
    ranked_ids.truncate(limit);

    let now = crate::db::now_unix();
    let mut out = Vec::new();
    let mut detail_stmt = db.conn.prepare(
        "SELECT d.id, d.path, d.filename, d.folder_path, d.ext, d.mtime,
                d.open_count, mc.one_line_summary, d.preview_text
         FROM documents d
         LEFT JOIN memory_cards mc ON mc.doc_id = d.id
         WHERE d.id = ?1",
    )?;

    for (doc_id, base_score) in ranked_ids {
        if let Ok(row) = detail_stmt.query_row(params![doc_id], |r| {
            let ext: String = r.get(4)?;
            let mtime: f64 = r.get(5)?;
            let open_count: i64 = r.get(6)?;
            let frecency = ((open_count.max(0) as f64) + 1.0).ln() * 20.0;

            // Recency bonus so newer revisions (e.g. v1.1 today vs v1.0 months ago) rank higher
            let age_days = ((now - mtime).max(0.0)) / 86_400.0;
            let recency_bonus = if age_days <= 7.0 {
                70.0
            } else if age_days <= 30.0 {
                35.0
            } else if age_days <= 180.0 {
                10.0
            } else {
                0.0
            };

            // Slight preference for real office documents over code repo txt/md files
            let office_bonus = if matches!(
                ext.as_str(),
                "hwp" | "hwpx" | "pdf" | "docx" | "doc" | "xlsx" | "xls" | "pptx" | "ppt"
            ) {
                45.0
            } else {
                0.0
            };

            let score = base_score + frecency + recency_bonus + office_bonus;
            Ok((
                score,
                InstantItem::Document {
                    doc_id: r.get(0)?,
                    path: r.get(1)?,
                    filename: r.get(2)?,
                    folder_path: r.get(3)?,
                    ext,
                    mtime,
                    summary: r.get(7)?,
                    snippet: r.get(8)?,
                    score,
                },
            ))
        }) {
            out.push(row);
        }
    }

    Ok(out)
}

pub fn extract_query_tokens(query: &str) -> Vec<String> {
    let stopwords = [
        "뭐더라",
        "뭐였지",
        "어디있지",
        "어디있더라",
        "찾아줘",
        "문서",
        "파일",
        "자료",
        "그거",
        "그때",
        "있었는데",
        "있었던",
        "있던",
        "관련",
        "관련된",
        "대한",
        "최신",
        "최근",
        "가장",
        "제일",
    ];
    query
        .split(is_token_separator)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(strip_korean_particle)
        .filter(|s| s.chars().count() >= 2 && !stopwords.contains(&s.as_str()))
        .collect()
}

fn is_token_separator(c: char) -> bool {
    c.is_whitespace() || matches!(c, '?' | '!' | ',' | '.' | '~' | '/' | '\'' | '"')
}

/// Tokens that were whole whitespace-separated words in `query`.
/// A word that punctuation splits into several pieces (`img.shields.io/badge`) contributes none of them.
fn standalone_tokens(query: &str) -> Vec<String> {
    query
        .split_whitespace()
        .filter(|word| word.split(is_token_separator).filter(|p| !p.is_empty()).count() == 1)
        .flat_map(extract_query_tokens)
        .collect()
}

fn strip_korean_particle(token: &str) -> String {
    let suffixes = [
        "에서", "으로", "까지", "부터", "에게", "한테", "처럼", "보다", "하고",
        "은", "는", "이", "가", "을", "를", "의", "에", "로", "와", "과", "도", "만",
    ];
    let char_len = token.chars().count();
    if char_len <= 2 {
        return token.to_string();
    }
    for suf in suffixes {
        if let Some(stripped) = token.strip_suffix(suf) {
            if stripped.chars().count() >= 2 {
                return stripped.to_string();
            }
        }
    }
    token.to_string()
}

fn max_opt(a: Option<f64>, b: Option<f64>) -> Option<f64> {
    match (a, b) {
        (Some(x), Some(y)) => Some(x.max(y)),
        (Some(x), None) => Some(x),
        (None, Some(y)) => Some(y),
        (None, None) => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::parser;
    use std::fs;

    fn search_ids(db: &Database, query: &str) -> Vec<i64> {
        let res = instant_search(
            db,
            &InstantSearchRequest {
                include_folders: true,
                query: query.to_string(),
                utc_offset_secs: None,
                apps: vec![],
                limit: 10,
            },
        )
        .unwrap();
        res.items
            .iter()
            .filter_map(|it| match it {
                InstantItem::Document { doc_id, .. } => Some(*doc_id),
                _ => None,
            })
            .collect()
    }

    #[test]
    fn two_char_query_matches_body_text_and_ranks_filename_hits_first() {
        let tmp_dir = std::env::temp_dir().join(format!("bbama_short_body_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp_dir);
        fs::create_dir_all(&tmp_dir).unwrap();

        // A: query word only in the body (filename/headings do not contain it)
        let a_path = tmp_dir.join("meeting_notes.md");
        fs::write(
            &a_path,
            "# Meeting notes\n\n## Agenda\n용역 계약 조건을 검토했다. 보안점검 절차도 확인했다.\n",
        )
        .unwrap();
        // B: query word in the filename
        let b_path = tmp_dir.join("계약_검토.md");
        fs::write(&b_path, "# Review\n\n## Schedule\n일정을 정리했다.\n").unwrap();
        // C: negative control
        let c_path = tmp_dir.join("lunch_menu.md");
        fs::write(&c_path, "# Lunch\n\n## Menu\n점심 메뉴를 정했다.\n").unwrap();

        let mut db = Database::open_in_memory().unwrap();
        let mut ids = Vec::new();
        for p in [&a_path, &b_path, &c_path] {
            let parsed = parser::markdown::parse_native_file(p, &tmp_dir).unwrap();
            ids.push(db.upsert_parsed_document(&parsed).unwrap().doc_id);
        }
        let (a, b, c) = (ids[0], ids[1], ids[2]);

        let hits = search_ids(&db, "계약");
        let pos = |id: i64| hits.iter().position(|x| *x == id);
        assert!(pos(a).is_some(), "body-only doc A must match 2-char query; hits={hits:?}");
        assert!(pos(b).is_some(), "filename doc B must match; hits={hits:?}");
        assert!(pos(c).is_none(), "negative control C must not match; hits={hits:?}");
        assert!(pos(b) < pos(a), "filename hit B must rank above body hit A; hits={hits:?}");

        // Regression: a >=3-char body word is still found through FTS5 trigram.
        let hits3 = search_ids(&db, "보안점검");
        assert!(hits3.contains(&a), "3+ char body query must still match A; hits={hits3:?}");
        assert!(!hits3.contains(&c));

        let _ = fs::remove_dir_all(&tmp_dir);
    }

    /// Writes `files` into a fresh temp dir and indexes them; returns (db, ids in input order, dir).
    fn index_fixture(tag: &str, files: &[(String, String)]) -> (Database, Vec<i64>, std::path::PathBuf) {
        let tmp_dir = std::env::temp_dir().join(format!("bbama_{tag}_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp_dir);
        fs::create_dir_all(&tmp_dir).unwrap();
        let mut db = Database::open_in_memory().unwrap();
        let mut ids = Vec::new();
        for (name, body) in files {
            let p = tmp_dir.join(name);
            fs::write(&p, body).unwrap();
            let parsed = parser::markdown::parse_native_file(&p, &tmp_dir).unwrap();
            ids.push(db.upsert_parsed_document(&parsed).unwrap().doc_id);
        }
        (db, ids, tmp_dir)
    }

    fn hybrid_ids(db: &Database, query: &str, limit: usize) -> Vec<i64> {
        search_documents_hybrid(db, query, limit)
            .unwrap()
            .into_iter()
            .filter_map(|(_, it)| match it {
                InstantItem::Document { doc_id, .. } => Some(doc_id),
                _ => None,
            })
            .collect()
    }

    const URL_QUERY: &str = "img.shields.io/badge/Kubernetes";

    fn url_fixture() -> Vec<(String, String)> {
        let mut files = vec![(
            "phrase_target.txt".to_string(),
            "배지 모음: ![k8s](https://img.shields.io/badge/Kubernetes-326ce5.svg) 로고".to_string(),
        )];
        // Fragment-only docs: every query word appears, but never as the exact URL string.
        for i in 0..4 {
            files.push((
                format!("fragments_{i}.txt"),
                "img shields io badge Kubernetes ".repeat(6),
            ));
        }
        // Docs dominated by the 2-char fragment `io`.
        for i in 0..8 {
            files.push((format!("dense_{i}.txt"), "io ".repeat(40 + i)));
        }
        files
    }

    #[test]
    fn whole_query_phrase_outranks_fragment_matches() {
        let (db, ids, tmp_dir) = index_fixture("phrase", &url_fixture());
        let target = ids[0];

        let hits = search_ids(&db, URL_QUERY);
        assert_eq!(hits.first(), Some(&target), "exact-string doc must be #1; hits={hits:?}");

        let hybrid = hybrid_ids(&db, URL_QUERY, 40);
        assert_eq!(hybrid.first(), Some(&target), "hybrid #1; hits={hybrid:?}");

        let _ = fs::remove_dir_all(&tmp_dir);
    }

    #[test]
    fn two_char_body_like_skips_fragments_but_keeps_standalone_words() {
        let (db, ids, tmp_dir) = index_fixture("standalone", &url_fixture());
        let dense: Vec<i64> = ids[5..].to_vec();

        // `io` is only a fragment of the URL query: dense-`io` docs must not get the body-LIKE boost.
        let url_hits = hybrid_ids(&db, URL_QUERY, 40);
        for d in &dense {
            assert!(!url_hits.contains(d), "fragment `io` must not body-match doc {d}; hits={url_hits:?}");
        }

        // `io` typed as its own word keeps the body-LIKE behavior.
        let io_hits = hybrid_ids(&db, "io", 40);
        for d in &dense {
            assert!(io_hits.contains(d), "standalone `io` must body-match doc {d}; hits={io_hits:?}");
        }
        // Mixed query: `io` stays standalone next to a URL-ish word.
        let mixed = hybrid_ids(&db, "io zzzz.yyyy", 40);
        assert!(dense.iter().all(|d| mixed.contains(d)), "standalone `io` in a mixed query; hits={mixed:?}");

        let _ = fs::remove_dir_all(&tmp_dir);
    }

    #[test]
    fn equal_scores_have_a_deterministic_order() {
        let files: Vec<(String, String)> = (0..6)
            .map(|i| (format!("tie_{i}.txt"), "계약 조항 검토".to_string()))
            .collect();
        let (db, ids, tmp_dir) = index_fixture("ties", &files);
        let set_mtimes = |mtimes: &[f64]| {
            for (id, m) in ids.iter().zip(mtimes) {
                db.conn
                    .execute("UPDATE documents SET mtime = ?1 WHERE id = ?2", params![m, id])
                    .unwrap();
            }
        };

        // Old mtimes (no recency bonus) keep final scores equal; mtime is the first tie-breaker.
        set_mtimes(&[1_000_003.0, 1_000_005.0, 1_000_001.0, 1_000_006.0, 1_000_002.0, 1_000_004.0]);
        let expected = vec![ids[3], ids[1], ids[5]];
        for run in 0..30 {
            assert_eq!(hybrid_ids(&db, "계약", 3), expected, "mtime desc tie-break, run {run}");
        }

        // Equal mtimes: doc_id desc is the last tie-breaker.
        set_mtimes(&[1_000_000.0; 6]);
        let expected = vec![ids[5], ids[4], ids[3]];
        for run in 0..30 {
            assert_eq!(hybrid_ids(&db, "계약", 3), expected, "doc_id desc tie-break, run {run}");
        }

        let _ = fs::remove_dir_all(&tmp_dir);
    }

    /// Indexes one `.txt` file per `(file stem, ext, body, mtime)` and rewrites `documents.ext` / `mtime`,
    /// so fixtures can carry any extension without needing a parser for it.
    fn ext_fixture(
        tag: &str,
        docs: &[(&str, &str, &str, f64)],
    ) -> (Database, Vec<i64>, std::path::PathBuf) {
        let files: Vec<(String, String)> = docs
            .iter()
            .map(|(stem, _, body, _)| (format!("{stem}.txt"), (*body).to_string()))
            .collect();
        let (db, ids, dir) = index_fixture(tag, &files);
        for (id, (_, ext, _, mtime)) in ids.iter().zip(docs) {
            db.conn
                .execute(
                    "UPDATE documents SET ext = ?1, mtime = ?2 WHERE id = ?3",
                    params![ext, mtime, id],
                )
                .unwrap();
        }
        (db, ids, dir)
    }

    fn search_items(db: &Database, query: &str, apps: Vec<crate::models::AppEntryInput>) -> Vec<InstantItem> {
        instant_search(
            db,
            &InstantSearchRequest {
                include_folders: true,
                query: query.to_string(),
                utc_offset_secs: None,
                apps,
                limit: 10,
            },
        )
        .unwrap()
        .items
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

    #[test]
    fn dot_ext_filter_restricts_results_to_that_extension() {
        let (db, ids, tmp_dir) = ext_fixture(
            "ext_dot",
            &[
                ("report_a", "pdf", "계약 조항 검토 결과", 1_000_000.0),
                ("report_b", "docx", "계약 조항 검토 결과", 1_000_000.0),
                ("report_c", "pdf", "점심 메뉴", 1_000_000.0),
            ],
        );
        let (pdf_match, docx_match, pdf_other) = (ids[0], ids[1], ids[2]);

        let hits = doc_ids(&search_items(&db, ".pdf 계약", vec![]));
        assert_eq!(hits, vec![pdf_match], "only the pdf containing 계약; hits={hits:?}");
        assert!(!hits.contains(&docx_match) && !hits.contains(&pdf_other));

        // Without the filter both 계약 documents match (sanity check on the fixture).
        let plain = doc_ids(&search_items(&db, "계약", vec![]));
        assert!(plain.contains(&pdf_match) && plain.contains(&docx_match), "plain={plain:?}");

        let _ = fs::remove_dir_all(&tmp_dir);
    }

    #[test]
    fn ext_prefix_alone_lists_that_extension_by_mtime_desc() {
        let (db, ids, tmp_dir) = ext_fixture(
            "ext_only",
            &[
                ("old", "hwpx", "첫 번째", 1_000_001.0),
                ("newest", "hwpx", "두 번째", 1_000_009.0),
                ("middle", "hwpx", "세 번째", 1_000_005.0),
                ("other", "pdf", "네 번째", 1_000_020.0),
            ],
        );

        for q in ["ext:HWPX", "ext:hwpx", ".HwPx"] {
            let hits = doc_ids(&search_items(&db, q, vec![]));
            assert_eq!(hits, vec![ids[1], ids[2], ids[0]], "query {q}: hwpx by mtime desc; hits={hits:?}");
        }

        let _ = fs::remove_dir_all(&tmp_dir);
    }

    #[test]
    fn multiple_ext_filters_are_or_ed() {
        let (db, ids, tmp_dir) = ext_fixture(
            "ext_or",
            &[
                ("a", "hwp", "분기 보고 자료", 1_000_000.0),
                ("b", "hwpx", "분기 보고 자료", 1_000_000.0),
                ("c", "pdf", "분기 보고 자료", 1_000_000.0),
                ("d", "hwp", "점심 메뉴", 1_000_000.0),
            ],
        );

        let hits = doc_ids(&search_items(&db, ".hwp .hwpx 보고", vec![]));
        assert!(hits.contains(&ids[0]) && hits.contains(&ids[1]), "hwp and hwpx matches; hits={hits:?}");
        assert!(!hits.contains(&ids[2]), "pdf must be excluded; hits={hits:?}");
        assert!(!hits.contains(&ids[3]), "non-matching hwp must be excluded; hits={hits:?}");

        let _ = fs::remove_dir_all(&tmp_dir);
    }

    #[test]
    fn dotted_url_token_is_not_an_ext_filter() {
        // `img.shields.io/badge/Kubernetes` and `a.b` style words contain dots but are not `.ext` words.
        let (db, ids, tmp_dir) = index_fixture("ext_url", &url_fixture());
        let hits = doc_ids(&search_items(&db, URL_QUERY, vec![]));
        assert_eq!(hits.first(), Some(&ids[0]), "URL query unchanged; hits={hits:?}");

        // Over-long or non-alphanumeric extensions are plain words, not filters.
        let (db2, ids2, tmp2) = ext_fixture(
            "ext_nofilter",
            &[("x", "pdf", "notes.verylongextension 기록", 1_000_000.0)],
        );
        let hits2 = doc_ids(&search_items(&db2, ".verylongextension 기록", vec![]));
        assert_eq!(hits2, vec![ids2[0]], "11+ char word is a search term; hits={hits2:?}");

        let _ = fs::remove_dir_all(&tmp_dir);
        let _ = fs::remove_dir_all(&tmp2);
    }

    #[test]
    fn apps_and_calculator_are_hidden_when_an_ext_filter_is_present() {
        let (db, ids, tmp_dir) = ext_fixture(
            "ext_apps",
            &[("calc_doc", "pdf", "계산기 사용법 안내", 1_000_000.0)],
        );
        let apps = vec![crate::models::AppEntryInput {
            name: "계산기".to_string(),
            localized_name: None,
            path: "/Applications/Calculator.app".to_string(),
            bundle_id: "com.apple.calculator".to_string(),
            launch_count: 5,
        }];

        // Without the filter the app is offered (sanity check).
        let plain = search_items(&db, "계산기", apps.clone());
        assert!(plain.iter().any(|it| matches!(it, InstantItem::App { .. })), "plain={plain:?}");

        let filtered = search_items(&db, ".pdf 계산기", apps.clone());
        assert!(
            filtered.iter().all(|it| matches!(it, InstantItem::Document { .. })),
            "documents only; items={filtered:?}"
        );
        assert_eq!(doc_ids(&filtered), vec![ids[0]]);

        // Filter-only query also returns no apps, and `.pdf 1+2` must not produce a calculator row.
        let only = search_items(&db, ".pdf", apps.clone());
        assert!(only.iter().all(|it| matches!(it, InstantItem::Document { .. })), "only={only:?}");
        let calc = search_items(&db, ".pdf 1+2", apps);
        assert!(calc.iter().all(|it| !matches!(it, InstantItem::Calculator { .. })), "calc={calc:?}");

        let _ = fs::remove_dir_all(&tmp_dir);
    }

    #[test]
    fn split_ext_filters_syntax_rules() {
        let s = |q: &str| split_ext_filters(q);
        assert_eq!(s(".pdf 계약"), (vec!["pdf".to_string()], "계약".to_string()));
        assert_eq!(s("EXT:HWPX 보고"), (vec!["hwpx".to_string()], "보고".to_string()));
        assert_eq!(
            s("보고 .hwp ext:hwpx .HWP"),
            (vec!["hwp".to_string(), "hwpx".to_string()], "보고".to_string())
        );
        // Not filters: bare dot / prefix, non-alphanumeric, too long, dots inside a longer token.
        for q in [".", "ext:", ".a-b", ".한글", ".abcdefghijk", "img.shields.io", "a.pdf", "ext:pdf.x", "..pdf"] {
            assert_eq!(s(q), (vec![], q.to_string()), "query {q:?} must stay a plain term");
        }
        // 10 alphanumerics is the upper bound.
        assert_eq!(s(".abcdefghij").0, vec!["abcdefghij".to_string()]);
        // An extension needs at least one ASCII letter: digits-only words (`.5`, `ext:123`) stay plain terms.
        for q in [".5", "ext:123", ".2024"] {
            assert_eq!(s(q), (vec![], q.to_string()), "query {q:?} must stay a plain term");
        }
        assert_eq!(s(".mp3 .7z .PDF").0, vec!["mp3".to_string(), "7z".to_string(), "pdf".to_string()]);
    }

    #[test]
    fn ext_filter_is_not_starved_by_other_extensions_filling_the_candidate_limits() {
        // 60 newer docx files match 계약 far better than the single old pdf; the filter must still surface the pdf.
        let mut docs: Vec<(String, &str, &str, f64)> = (0..60)
            .map(|i| (format!("many_{i}"), "docx", "계약 계약 계약 조항 검토", 2_000_000.0 + i as f64))
            .collect();
        docs.push(("lone_pdf".to_string(), "pdf", "계약 조항", 1_000_000.0));
        let refs: Vec<(&str, &str, &str, f64)> =
            docs.iter().map(|(a, b, c, d)| (a.as_str(), *b, *c, *d)).collect();
        let (db, ids, tmp_dir) = ext_fixture("ext_starve", &refs);

        let hits = doc_ids(&search_items(&db, ".pdf 계약", vec![]));
        assert_eq!(hits, vec![*ids.last().unwrap()], "hits={hits:?}");
        // 2-char body path and filename LIKE path (3b/3b') are covered by the same query ("계약" is 2 chars).
        let _ = fs::remove_dir_all(&tmp_dir);
    }
}
