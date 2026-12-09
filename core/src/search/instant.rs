use rusqlite::params;
use std::collections::HashMap;
use std::time::Instant;

use crate::db::{Database, DbResult, graph};
use crate::models::{InstantItem, InstantSearchRequest, InstantSearchResponse};
use crate::search::{calculator, hangul};

pub fn instant_search(
    db: &Database,
    req: &InstantSearchRequest,
) -> DbResult<InstantSearchResponse> {
    let started = Instant::now();
    let normalized_query = hangul::normalize_hangul_nfc(req.query.trim());
    let query = normalized_query.as_str();
    let limit = req.limit.clamp(1, 30);

    if query.is_empty() {
        // Show recently opened / modified documents when query is empty
        let recent = recent_documents(db, limit.min(8))?;
        return Ok(InstantSearchResponse {
            items: recent,
            suggest_ai: false,
            elapsed_ms: started.elapsed().as_secs_f64() * 1000.0,
        });
    }

    let mut items: Vec<(f64, InstantItem)> = Vec::new();

    // 1. Calculator
    if let Some(res) = calculator::evaluate_expression(query) {
        items.push((
            2000.0,
            InstantItem::Calculator {
                expression: query.to_string(),
                result: res,
                score: 2000.0,
            },
        ));
    }

    // 2. App launcher fuzzy matching (including Korean choseong)
    for app in &req.apps {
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

    // 3. Document search: FTS5 (trigram) + short-token LIKE + Graph boost
    let doc_hits = search_documents_hybrid(db, query, limit)?;
    for (score, item) in doc_hits {
        items.push((score, item));
    }

    items.sort_by(|a, b| b.0.partial_cmp(&a.0).unwrap_or(std::cmp::Ordering::Equal));
    items.truncate(limit);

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
        suggest_ai,
        elapsed_ms: started.elapsed().as_secs_f64() * 1000.0,
    })
}

fn recent_documents(db: &Database, limit: usize) -> DbResult<Vec<InstantItem>> {
    let mut stmt = db.conn.prepare(
        "SELECT d.id, d.path, d.filename, d.folder_path, d.ext, d.mtime,
                mc.one_line_summary, d.preview_text
         FROM documents d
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

pub fn search_documents_hybrid(
    db: &Database,
    query: &str,
    limit: usize,
) -> DbResult<Vec<(f64, InstantItem)>> {
    let query = hangul::normalize_hangul_nfc(query);
    let query = query.as_str();
    let tokens = extract_query_tokens(query);
    if tokens.is_empty() {
        return Ok(vec![]);
    }

    let mut scores: HashMap<i64, f64> = HashMap::new();

    // 3a. FTS5 trigram search for tokens >= 3 chars
    let fts_tokens: Vec<String> = tokens
        .iter()
        .filter(|t| t.chars().count() >= 3)
        .map(|t| format!("\"{}\"", t.replace('"', "")))
        .collect();

    if !fts_tokens.is_empty() {
        let fts_query = fts_tokens.join(" OR ");
        // bm25 returns negative values (more negative = better match)
        let mut stmt = db.conn.prepare(
            "SELECT doc_id,
                    -bm25(docs_fts, 10.0, 6.0, 5.0, 8.0, 8.0, 6.0, 1.5) AS rank
             FROM docs_fts
             WHERE docs_fts MATCH ?1
             ORDER BY rank DESC
             LIMIT ?2",
        )?;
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

    // 3b. Short token (1-2 chars) & filename/summary LIKE fallback (also handles 2-char Korean nouns like "예산", "계약")
    let mut like_stmt = db.conn.prepare(
        "SELECT d.id, d.filename, d.folder_path, COALESCE(mc.one_line_summary, ''), COALESCE(mc.colloquial_tags, '')
         FROM documents d
         LEFT JOIN memory_cards mc ON mc.doc_id = d.id
         WHERE d.parse_status = 'ok'
           AND (
             LOWER(d.filename) LIKE ?1
             OR LOWER(d.folder_path) LIKE ?1
             OR LOWER(COALESCE(d.toc_text, '')) LIKE ?1
             OR LOWER(COALESCE(mc.one_line_summary, '')) LIKE ?1
             OR LOWER(COALESCE(mc.colloquial_tags, '')) LIKE ?1
           )
         LIMIT 40",
    )?;

    for token in &tokens {
        if token.chars().count() < 2 {
            continue;
        }
        let pat = format!("%{}%", token.to_lowercase());
        if let Ok(rows) = like_stmt.query_map(params![pat], |r| {
            Ok((
                r.get::<_, i64>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, String>(3)?,
                r.get::<_, String>(4)?,
            ))
        }) {
            let t_lower = token.to_lowercase();
            for row in rows.flatten() {
                let (doc_id, fname, fpath, summary, tags) = row;
                let mut boost = 120.0;
                if fname.to_lowercase().contains(&t_lower) {
                    boost += 260.0;
                }
                if summary.to_lowercase().contains(&t_lower)
                    || tags.to_lowercase().contains(&t_lower)
                {
                    boost += 180.0;
                }
                if fpath.to_lowercase().contains(&t_lower) {
                    boost += 100.0;
                }
                *scores.entry(doc_id).or_insert(0.0) += boost;
            }
        }
    }

    // 3c. Choseong filename match (e.g. "ㄱㅈㅅ" -> "견적서.hwpx")
    let trimmed_chars: Vec<char> = query.chars().filter(|c| !c.is_whitespace()).collect();
    if !trimmed_chars.is_empty() && trimmed_chars.iter().all(|c| hangul::is_choseong_char(*c)) {
        let mut fname_stmt = db.conn.prepare(
            "SELECT id, filename FROM documents WHERE parse_status = 'ok'",
        )?;
        if let Ok(rows) = fname_stmt.query_map([], |r| {
            Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?))
        }) {
            for row in rows.flatten() {
                let (doc_id, fname) = row;
                if let Some(fs) = hangul::fuzzy_score(query, &fname) {
                    *scores.entry(doc_id).or_insert(0.0) += fs * 0.8;
                }
            }
        }
    }

    // 3d. Graph boost
    for (doc_id, gscore) in graph::find_graph_candidate_docs(db, &tokens, 25)? {
        *scores.entry(doc_id).or_insert(0.0) += gscore * 80.0;
    }

    if scores.is_empty() {
        return Ok(vec![]);
    }

    let mut ranked_ids: Vec<(i64, f64)> = scores.into_iter().collect();
    ranked_ids.sort_by(|a, b| b.1.partial_cmp(&a.1).unwrap_or(std::cmp::Ordering::Equal));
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
        .split(|c: char| c.is_whitespace() || matches!(c, '?' | '!' | ',' | '.' | '~' | '/' | '\'' | '"'))
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(strip_korean_particle)
        .filter(|s| s.chars().count() >= 2 && !stopwords.contains(&s.as_str()))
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
