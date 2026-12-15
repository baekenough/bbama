//! Date and folder filter tokens for instant search, on top of the extension filter (`.pdf`, `ext:pdf`)
//! that instant search already understands.
//!
//! A query such as `.pdf 견적서 최근7일 폴더:위탁` is split into date / folder filters and the remaining
//! words (`.pdf 견적서`). Extension words are left in place and resolved by
//! [`instant::split_ext_filters`], so there is a single extension syntax (and the launcher's extension
//! chips keep working). Only explicit forms count as filters, so a plain word like `pdf` or `2026년`
//! keeps working as a search word:
//!
//! - Date (file modified time, local calendar): `오늘`, `어제`, `그저께`, `이번주`, `지난주`, `이번달`,
//!   `지난달`, `올해`, `작년`, `최근7일` / `최근 7일` / `최근2주` / `최근3개월` / `최근1년`, and with a
//!   `날짜:` / `기간:` / `date:` key also absolute values: `날짜:2026`, `날짜:2026-11`,
//!   `날짜:2026년11월`, `날짜:11월` (this year), `날짜:2026-11-03`. Several date filters intersect.
//! - Folder: `폴더:위탁`, `folder:`, `in:`, `위치:`, `경로:`; quote names with spaces
//!   (`폴더:"마켓 상품"`). Matched as a substring of the folder path; several folders must all match.
//! - Korean type keys are shorthands that expand into extension words: `엑셀:` → `.xlsx .xls`,
//!   `한글:` → `.hwp .hwpx`, `워드:`, `피피티:`, `피디에프:`/`pdf:`, `텍스트:`, `마크다운:`, and
//!   `형식:엑셀,pdf` (text may follow the colon, e.g. `pdf:견적서`). Groups match the launcher chips.
//!
//! Queries without any of these tokens are not touched at all: `ParsedQuery::is_active` is false,
//! `rewritten` is `None`, and instant search runs exactly as before.

use rusqlite::params_from_iter;
use rusqlite::types::Value;
use serde::{Deserialize, Serialize};

use crate::db::{Database, DbResult};
use crate::models::{InstantItem, InstantSearchResponse};
use crate::search::{hangul, instant};

/// Extensions bbama indexes (scanner whitelist). `.xyz` for anything else stays a search word.
const KNOWN_EXTS: &[&str] = &[
    "hwp", "hwpx", "pdf", "docx", "doc", "xlsx", "xls", "pptx", "ppt", "md", "txt", "csv", "rtf", "html", "htm",
];

/// Keys whose value is a type list (`형식:엑셀,pdf`). `ext:` is the core extension syntax and stays untouched.
const TYPE_KEYS: &[&str] = &["형식", "종류", "확장자"];
const DATE_KEYS: &[&str] = &["날짜", "기간", "date", "수정일"];
const FOLDER_KEYS: &[&str] = &["폴더", "folder", "in", "위치", "경로"];

/// One active filter, shown as a chip above the launcher results.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct FilterChip {
    /// `date` | `folder` (extension filters have their own chips in the launcher)
    pub kind: String,
    pub label: String,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct ParsedQuery {
    /// Remaining search words (date / folder tokens removed, Korean type keys expanded into `.ext`
    /// words), joined by single spaces. Extension words are resolved later by `split_ext_filters`.
    pub text: String,
    /// `Some(text)` when only Korean type keys were found: the query to hand to the normal search.
    pub rewritten: Option<String>,
    /// Allowed extensions (lowercase), filled from `text` by [`filtered_search`]. Empty = any.
    pub exts: Vec<String>,
    /// Inclusive lower bound on `mtime` (unix seconds).
    pub since: Option<f64>,
    /// Exclusive upper bound on `mtime` (unix seconds).
    pub until: Option<f64>,
    /// Lowercased substrings that must all appear in `folder_path`.
    pub folders: Vec<String>,
    pub chips: Vec<FilterChip>,
}

impl ParsedQuery {
    pub fn is_active(&self) -> bool {
        !self.chips.is_empty()
    }

    /// Whether a document passes every filter (used to post-filter hybrid search hits).
    pub fn matches(&self, ext: &str, mtime: f64, folder_path: &str) -> bool {
        if !self.exts.is_empty() && !self.exts.iter().any(|e| e.eq_ignore_ascii_case(ext)) {
            return false;
        }
        if let Some(s) = self.since
            && mtime < s
        {
            return false;
        }
        if let Some(u) = self.until
            && mtime >= u
        {
            return false;
        }
        let folder = hangul::normalize_hangul_nfc(folder_path).to_lowercase();
        self.folders.iter().all(|f| folder.contains(f.as_str()))
    }
}

/// Parses filter tokens. `utc_offset_secs` is the user's local offset (e.g. 32400 for KST) and
/// `now` the current unix time; both are parameters so tests are deterministic.
pub fn parse(query: &str, utc_offset_secs: i64, now: f64) -> ParsedQuery {
    let query = hangul::normalize_hangul_nfc(query);
    let tokens = split_tokens(&query);
    let today = local_day(now, utc_offset_secs);

    let mut out = ParsedQuery::default();
    let mut text: Vec<String> = Vec::new();
    let mut expanded_type_key = false;
    let mut date_labels: Vec<String> = Vec::new();

    let mut i = 0;
    while i < tokens.len() {
        let tok = tokens[i].as_str();

        // `최근 7일` written as two words.
        if tok == "최근"
            && let Some(next) = tokens.get(i + 1)
            && let Some((range, label)) = parse_relative_word(&format!("최근{next}"), today)
        {
            push_date(&mut out, range, utc_offset_secs);
            date_labels.push(label);
            i += 2;
            continue;
        }

        if let Some((range, label)) = parse_relative_word(tok, today) {
            push_date(&mut out, range, utc_offset_secs);
            date_labels.push(label);
        } else if let Some((key, value)) = split_key_value(tok) {
            let key_l = key.to_lowercase();
            if TYPE_KEYS.contains(&key_l.as_str()) {
                match parse_type_list(&value) {
                    Some(exts) => {
                        text.extend(exts.iter().map(|e| format!(".{e}")));
                        expanded_type_key = true;
                    }
                    None => text.push(tok.to_string()),
                }
            } else if DATE_KEYS.contains(&key_l.as_str()) {
                match parse_date_value(&value, today) {
                    Some((range, label)) => {
                        push_date(&mut out, range, utc_offset_secs);
                        date_labels.push(label);
                    }
                    None => text.push(tok.to_string()),
                }
            } else if FOLDER_KEYS.contains(&key_l.as_str()) {
                let v = value.trim();
                if v.is_empty() {
                    text.push(tok.to_string());
                } else {
                    out.folders.push(v.to_lowercase());
                    out.chips.push(FilterChip { kind: "folder".into(), label: format!("폴더: {v}") });
                }
            } else if let Some(exts) = type_alias(&key_l) {
                // `엑셀:` or `pdf:견적서` — alias as key, optional search text after the colon.
                text.extend(exts.iter().map(|e| format!(".{e}")));
                expanded_type_key = true;
                let rest = value.trim();
                if !rest.is_empty() {
                    text.push(rest.to_string());
                }
            } else {
                text.push(tok.to_string());
            }
        } else {
            text.push(tok.to_string());
        }
        i += 1;
    }

    if !date_labels.is_empty() {
        dedup_keep_order(&mut date_labels);
        out.chips.insert(0, FilterChip { kind: "date".into(), label: date_labels.join(" · ") });
    }
    out.text = text.join(" ");
    if expanded_type_key && !out.is_active() {
        out.rewritten = Some(out.text.clone());
    }
    out
}

/// Instant search with active filters: documents only (no apps / calculator), restricted to the
/// filters. Filter-only queries list matching documents newest first.
pub fn filtered_search(
    db: &Database,
    parsed: &ParsedQuery,
    limit: usize,
    started: std::time::Instant,
) -> DbResult<InstantSearchResponse> {
    // Extension words (`.pdf`, `ext:pdf`, expanded `엑셀:`) use the core extension filter syntax.
    let (exts, rest) = instant::split_ext_filters(&parsed.text);
    let parsed = &ParsedQuery { exts, ..parsed.clone() };
    let text = rest.trim();
    let tokens = instant::extract_query_tokens(text);

    let items = if text.is_empty() || tokens.is_empty() {
        list_by_recency(db, parsed, limit)?
    } else {
        search_with_filters(db, parsed, text, &tokens, limit)?
    };

    let suggest_ai = items.is_empty() && text.chars().count() >= 2;
    Ok(InstantSearchResponse {
        items,
        filters: parsed.chips.clone(),
        suggest_ai,
        elapsed_ms: started.elapsed().as_secs_f64() * 1000.0,
    })
}

fn where_clause(parsed: &ParsedQuery, args: &mut Vec<Value>) -> String {
    let mut conds = vec!["d.parse_status = 'ok'".to_string()];
    if !parsed.exts.is_empty() {
        let marks = vec!["?"; parsed.exts.len()].join(", ");
        conds.push(format!("LOWER(d.ext) IN ({marks})"));
        args.extend(parsed.exts.iter().map(|e| Value::Text(e.clone())));
    }
    if let Some(s) = parsed.since {
        conds.push("d.mtime >= ?".into());
        args.push(Value::Real(s));
    }
    if let Some(u) = parsed.until {
        conds.push("d.mtime < ?".into());
        args.push(Value::Real(u));
    }
    for f in &parsed.folders {
        conds.push("LOWER(d.folder_path) LIKE ? ESCAPE '\\'".into());
        args.push(Value::Text(format!("%{}%", escape_like(f))));
    }
    conds.join(" AND ")
}

fn list_by_recency(db: &Database, parsed: &ParsedQuery, limit: usize) -> DbResult<Vec<InstantItem>> {
    let mut args = Vec::new();
    let wc = where_clause(parsed, &mut args);
    args.push(Value::Integer(limit as i64));
    let sql = format!(
        "SELECT d.id, d.path, d.filename, d.folder_path, d.ext, d.mtime,
                mc.one_line_summary, d.preview_text
         FROM documents d
         LEFT JOIN memory_cards mc ON mc.doc_id = d.id
         WHERE {wc}
         ORDER BY d.mtime DESC, d.id DESC
         LIMIT ?"
    );
    let mut stmt = db.conn.prepare(&sql)?;
    let rows = stmt.query_map(params_from_iter(args), |r| {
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
    rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
}

fn search_with_filters(
    db: &Database,
    parsed: &ParsedQuery,
    text: &str,
    tokens: &[String],
    limit: usize,
) -> DbResult<Vec<InstantItem>> {
    // 1. Normal hybrid ranking over a wider pool, keeping only hits that pass the filters.
    let mut ranked: Vec<(f64, f64, i64, InstantItem)> = Vec::new();
    let mut seen = std::collections::HashSet::new();
    for (score, item) in instant::search_documents_hybrid_filtered(db, text, 60, &parsed.exts)? {
        if let InstantItem::Document { doc_id, ext, mtime, folder_path, .. } = &item
            && parsed.matches(ext, *mtime, folder_path)
            && seen.insert(*doc_id)
        {
            ranked.push((score, *mtime, *doc_id, item));
        }
    }

    // 2. The hybrid pool is capped per stage, so a narrow filter can leave it empty. Fill up with
    //    filtered documents containing every word in name / folder / outline / body, newest first,
    //    ranked below the hybrid hits.
    if ranked.len() < limit {
        let mut args = Vec::new();
        let wc = where_clause(parsed, &mut args);
        let mut word_conds = Vec::new();
        for t in tokens {
            let pat = format!("%{}%", escape_like(&t.to_lowercase()));
            for _ in 0..3 {
                args.push(Value::Text(pat.clone()));
            }
            let body = if t.chars().count() == 2 {
                let (lo, hi, _) = crate::db::pairs::bounds(t);
                args.extend([Value::Text(lo), Value::Text(hi)]);
                "SELECT m.doc_id FROM pair_vocab v CROSS JOIN document_sections m ON m.set_id=v.doc
                 WHERE v.term>=? AND v.term<?"
            } else {
                args.push(Value::Text(format!(
                    r#"body_text : "{}""#,
                    t.to_lowercase().replace('"', "\"\"")
                )));
                "SELECT rowid FROM docs_fts WHERE docs_fts MATCH ?"
            };
            word_conds.push(format!(
                "(LOWER(d.filename) LIKE ? ESCAPE '\\' OR LOWER(d.folder_path) LIKE ? ESCAPE '\\'
                  OR LOWER(COALESCE(d.toc_text, '')) LIKE ? ESCAPE '\\'
                  OR d.id IN ({body}))"
            ));
        }
        args.push(Value::Integer(200));
        let sql = format!(
            "SELECT d.id, d.path, d.filename, d.folder_path, d.ext, d.mtime,
                    mc.one_line_summary, d.preview_text
             FROM documents d
             LEFT JOIN memory_cards mc ON mc.doc_id = d.id
             WHERE {wc} AND {}
             ORDER BY d.mtime DESC, d.id DESC
             LIMIT ?",
            word_conds.join(" AND ")
        );
        let mut stmt = db.conn.prepare(&sql)?;
        let rows = stmt.query_map(params_from_iter(args), |r| {
            Ok((
                r.get::<_, i64>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, String>(3)?,
                r.get::<_, String>(4)?,
                r.get::<_, f64>(5)?,
                r.get::<_, Option<String>>(6)?,
                r.get::<_, Option<String>>(7)?,
            ))
        })?;
        for row in rows {
            let (doc_id, path, filename, folder_path, ext, mtime, summary, snippet) = row?;
            if !seen.insert(doc_id) {
                continue;
            }
            let fname_l = filename.to_lowercase();
            let in_name = tokens.iter().all(|t| fname_l.contains(&t.to_lowercase()));
            let score = if in_name { 90.0 } else { 60.0 };
            ranked.push((
                score,
                mtime,
                doc_id,
                InstantItem::Document {
                    doc_id, path, filename, folder_path, ext, mtime, summary, snippet, score,
                },
            ));
        }
    }

    ranked.sort_by(|a, b| {
        b.0.partial_cmp(&a.0)
            .unwrap_or(std::cmp::Ordering::Equal)
            .then_with(|| b.1.partial_cmp(&a.1).unwrap_or(std::cmp::Ordering::Equal))
            .then_with(|| b.2.cmp(&a.2))
    });
    ranked.truncate(limit);
    Ok(ranked.into_iter().map(|(_, _, _, item)| item).collect())
}

// ---------------------------------------------------------------------------------------------
// Token helpers

/// Whitespace split that keeps `key:"quoted value"` together.
fn split_tokens(q: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    let mut in_quote = false;
    for c in q.chars() {
        if c == '"' && (in_quote || cur.ends_with(':')) {
            in_quote = !in_quote;
            cur.push(c);
        } else if c.is_whitespace() && !in_quote {
            if !cur.is_empty() {
                out.push(std::mem::take(&mut cur));
            }
        } else {
            cur.push(c);
        }
    }
    if !cur.is_empty() {
        out.push(cur);
    }
    out
}

/// `key:value` → (key, unquoted value). Key must be non-empty and contain no `/` (keeps URLs out).
fn split_key_value(tok: &str) -> Option<(String, String)> {
    let (key, value) = tok.split_once(':')?;
    if key.is_empty() || key.contains('/') || value.starts_with("//") {
        return None;
    }
    let value = value.trim_matches('"').to_string();
    Some((key.to_string(), value))
}

/// Type alias → extensions, grouped like the launcher's extension chips (`hwp` → hwp+hwpx), then
/// exact known extensions (`xlsx:`).
fn type_alias(word: &str) -> Option<Vec<String>> {
    let w = word.trim().to_lowercase();
    let group: Option<&[&str]> = match w.as_str() {
        "pdf" | "피디에프" => Some(&["pdf"]),
        "hwp" | "한글" | "한글문서" | "아래아한글" | "한컴" => Some(&["hwp", "hwpx"]),
        "excel" | "엑셀" => Some(&["xlsx", "xls"]),
        "word" | "워드" => Some(&["docx", "doc"]),
        "ppt" | "powerpoint" | "피피티" | "파워포인트" => Some(&["pptx", "ppt"]),
        "text" | "텍스트" => Some(&["txt"]),
        "markdown" | "마크다운" => Some(&["md"]),
        _ => None,
    };
    if let Some(exts) = group {
        return Some(exts.iter().map(|s| s.to_string()).collect());
    }
    if KNOWN_EXTS.contains(&w.as_str()) {
        return Some(vec![w]);
    }
    None
}

fn parse_type_list(value: &str) -> Option<Vec<String>> {
    let mut exts = Vec::new();
    for part in value.split([',', '/', '|']).map(|p| p.trim().trim_start_matches('.')) {
        if part.is_empty() {
            continue;
        }
        add_exts(&mut exts, &type_alias(part)?);
    }
    if exts.is_empty() { None } else { Some(exts) }
}

fn add_exts(dst: &mut Vec<String>, src: &[String]) {
    for e in src {
        if !dst.contains(e) {
            dst.push(e.clone());
        }
    }
}

fn dedup_keep_order(v: &mut Vec<String>) {
    let mut seen = std::collections::HashSet::new();
    v.retain(|s| seen.insert(s.clone()));
}

fn escape_like(s: &str) -> String {
    s.replace('\\', "\\\\").replace('%', "\\%").replace('_', "\\_")
}

// ---------------------------------------------------------------------------------------------
// Dates. Ranges are local-calendar day numbers [start, end) (days since 1970-01-01 local).

type DayRange = (i64, i64);

fn push_date(out: &mut ParsedQuery, (start, end): DayRange, off: i64) {
    let s = (start * 86_400 - off) as f64;
    let e = (end * 86_400 - off) as f64;
    out.since = Some(out.since.map_or(s, |x| x.max(s)));
    out.until = Some(out.until.map_or(e, |x| x.min(e)));
}

fn local_day(now: f64, off: i64) -> i64 {
    (now.floor() as i64 + off).div_euclid(86_400)
}

/// Bare relative words: unambiguous (none appear as search words in practice).
fn parse_relative_word(tok: &str, today: i64) -> Option<(DayRange, String)> {
    let (y, m, _) = civil_from_days(today);
    // Monday-start week (Korean convention). 1970-01-01 was a Thursday.
    let weekday_mon0 = (today + 3).rem_euclid(7);
    let week_start = today - weekday_mon0;
    let r = match tok {
        "오늘" => ((today, today + 1), "오늘".to_string()),
        "어제" => ((today - 1, today), "어제".to_string()),
        "그제" | "그저께" => ((today - 2, today - 1), "그저께".to_string()),
        "이번주" => ((week_start, week_start + 7), "이번 주".to_string()),
        "지난주" => ((week_start - 7, week_start), "지난주".to_string()),
        "이번달" => (month_range(y, m), "이번 달".to_string()),
        "지난달" => {
            let (py, pm) = if m == 1 { (y - 1, 12) } else { (y, m - 1) };
            (month_range(py, pm), "지난달".to_string())
        }
        "올해" => (year_range(y), "올해".to_string()),
        "작년" => (year_range(y - 1), "작년".to_string()),
        _ => return parse_recent(tok, today),
    };
    Some(r)
}

/// `최근7일`, `최근2주`, `최근3개월` / `최근3달`, `최근1년` — counted back from today (inclusive).
fn parse_recent(tok: &str, today: i64) -> Option<(DayRange, String)> {
    let rest = tok.strip_prefix("최근")?;
    let digits: String = rest.chars().take_while(|c| c.is_ascii_digit()).collect();
    let n: i64 = digits.parse().ok()?;
    if n == 0 || n > 3650 {
        return None;
    }
    let unit = &rest[digits.len()..];
    let (days, label) = match unit {
        "일" => (n, format!("최근 {n}일")),
        "주" | "주일" => (n * 7, format!("최근 {n}주")),
        "개월" | "달" => {
            let (y, m, d) = civil_from_days(today);
            let total = y * 12 + (m as i64 - 1) - n;
            let (ny, nm) = (total.div_euclid(12), (total.rem_euclid(12) + 1) as u32);
            let dd = d.min(days_in_month(ny, nm));
            let start = days_from_civil(ny, nm, dd);
            return Some(((start + 1, today + 1), format!("최근 {n}개월")));
        }
        "년" => (n * 365, format!("최근 {n}년")),
        _ => return None,
    };
    Some(((today - days + 1, today + 1), label))
}

/// Values after `날짜:`: relative words, `2026`, `2026년`, `2026-11`, `2026.11`, `2026년11월`,
/// `11월` (this year), `2026-11-03`, `2026.11.3`, `2026년11월3일`.
fn parse_date_value(value: &str, today: i64) -> Option<(DayRange, String)> {
    let v = value.trim();
    if let Some(r) = parse_relative_word(v, today) {
        return Some(r);
    }
    let (cy, _, _) = civil_from_days(today);
    let nums: Vec<&str> = v
        .split(|c: char| matches!(c, '-' | '.' | '/' | '년' | '월' | '일'))
        .filter(|s| !s.is_empty())
        .collect();
    if nums.iter().any(|s| !s.chars().all(|c| c.is_ascii_digit())) || nums.is_empty() {
        return None;
    }
    let n: Vec<i64> = nums.iter().map(|s| s.parse().ok()).collect::<Option<_>>()?;
    let month_only = v.ends_with('월') && !v.contains('년') && n.len() == 1;
    match n.as_slice() {
        [m] if month_only && (1..=12).contains(m) => {
            Some((month_range(cy, *m as u32), format!("{cy}년 {m}월")))
        }
        [y] if (1970..=2100).contains(y) => Some((year_range(*y), format!("{y}년"))),
        [y, m] if (1970..=2100).contains(y) && (1..=12).contains(m) => {
            Some((month_range(*y, *m as u32), format!("{y}년 {m}월")))
        }
        [y, m, d]
            if (1970..=2100).contains(y)
                && (1..=12).contains(m)
                && *d >= 1
                && *d <= days_in_month(*y, *m as u32) as i64 =>
        {
            let day = days_from_civil(*y, *m as u32, *d as u32);
            Some(((day, day + 1), format!("{y}년 {m}월 {d}일")))
        }
        _ => None,
    }
}

fn month_range(y: i64, m: u32) -> DayRange {
    let start = days_from_civil(y, m, 1);
    (start, start + days_in_month(y, m) as i64)
}

fn year_range(y: i64) -> DayRange {
    (days_from_civil(y, 1, 1), days_from_civil(y + 1, 1, 1))
}

fn days_in_month(y: i64, m: u32) -> u32 {
    match m {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        _ if (y % 4 == 0 && y % 100 != 0) || y % 400 == 0 => 29,
        _ => 28,
    }
}

/// Howard Hinnant's days_from_civil (proleptic Gregorian).
fn days_from_civil(y: i64, m: u32, d: u32) -> i64 {
    let y = if m <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let m = m as i64;
    let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + d as i64 - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

fn civil_from_days(z: i64) -> (i64, u32, u32) {
    let z = z + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let m = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    let y = yoe + era * 400 + if m <= 2 { 1 } else { 0 };
    (y, m, d)
}

#[cfg(test)]
mod tests {
    use super::*;

    const KST: i64 = 9 * 3600;
    // 2026-12-11 (Fri) 15:00 KST
    fn now() -> f64 {
        (days_from_civil(2026, 12, 11) * 86_400 + 15 * 3600 - KST) as f64
    }
    fn kst(y: i64, m: u32, d: u32) -> f64 {
        (days_from_civil(y, m, d) * 86_400 - KST) as f64
    }
    fn p(q: &str) -> ParsedQuery {
        parse(q, KST, now())
    }

    #[test]
    fn civil_roundtrip() {
        for z in [-1000, 0, 365, 20_000, 20_798, 25_000] {
            let (y, m, d) = civil_from_days(z);
            assert_eq!(days_from_civil(y, m, d), z);
        }
        assert_eq!(civil_from_days(0), (1970, 1, 1));
        assert_eq!(days_in_month(2028, 2), 29);
        assert_eq!(days_in_month(2100, 2), 28);
    }

    #[test]
    fn plain_queries_are_not_filters() {
        for q in [
            "pdf 견적서", "2026년 정산", "11월 매출", "G2026_11월", "1+1", "n 견적서 양식",
            "https://example.com/a:b", "10:30 회의", "견적서.pdf", "최근 견적서", "파일 정리",
            "폴더", "in", "ext:zip", "날짜:내일", "폴더:", "a.b", ".zip", "최근0일", "", "ㄱㅈㅅ",
        ] {
            assert!(!p(q).is_active(), "{q} should not be a filter query");
        }
    }

    #[test]
    fn extension_words_are_left_to_the_core_filter() {
        // `.pdf` / `ext:pdf` belong to instant search's own extension filter: untouched here.
        for q in [".pdf 견적서", "ext:pdf", ".HWPX", "ext:xlsx 정산"] {
            let parsed = p(q);
            assert!(!parsed.is_active() && parsed.rewritten.is_none(), "{q}");
        }
        let q = p(".pdf 최근7일 견적서");
        assert_eq!(q.text, ".pdf 견적서");
        assert_eq!(q.chips.len(), 1);
        assert_eq!(q.chips[0].kind, "date");
    }

    #[test]
    fn korean_type_keys_expand_into_extension_words() {
        assert_eq!(p("엑셀: 정산").rewritten.as_deref(), Some(".xlsx .xls 정산"));
        assert_eq!(p("형식:엑셀,pdf").rewritten.as_deref(), Some(".xlsx .xls .pdf"));
        assert_eq!(p("한글: 계약").rewritten.as_deref(), Some(".hwp .hwpx 계약"));
        assert_eq!(p("pdf:견적서").rewritten.as_deref(), Some(".pdf 견적서"));
        assert_eq!(p("PPT:").rewritten.as_deref(), Some(".pptx .ppt"));
        assert_eq!(p("워드: .pdf 보고서").rewritten.as_deref(), Some(".docx .doc .pdf 보고서"));
        // The expanded words are what the core extension filter reads.
        let (exts, rest) = instant::split_ext_filters(p("엑셀: 정산").rewritten.as_deref().unwrap());
        assert_eq!((exts, rest.as_str()), (vec!["xlsx".to_string(), "xls".to_string()], "정산"));
        // With a date / folder filter the expansion stays in `text` for the filtered path.
        let q = p("엑셀: 정산 최근3개월");
        assert!(q.is_active() && q.rewritten.is_none());
        assert_eq!(q.text, ".xlsx .xls 정산");
        assert!(p("형식:zip").rewritten.is_none());
    }

    #[test]
    fn date_filters_local_calendar() {
        let q = p("오늘");
        assert_eq!((q.since, q.until), (Some(kst(2026, 12, 11)), Some(kst(2026, 12, 12))));
        assert_eq!(q.text, "");
        let q = p("어제 회의록");
        assert_eq!((q.since, q.until), (Some(kst(2026, 12, 10)), Some(kst(2026, 12, 11))));
        assert_eq!(q.text, "회의록");
        // 2026-12-11 is a Friday → week starts Monday 12-07.
        let q = p("이번주");
        assert_eq!((q.since, q.until), (Some(kst(2026, 12, 7)), Some(kst(2026, 12, 14))));
        let q = p("지난주");
        assert_eq!((q.since, q.until), (Some(kst(2026, 11, 30)), Some(kst(2026, 12, 7))));
        let q = p("이번달");
        assert_eq!((q.since, q.until), (Some(kst(2026, 12, 1)), Some(kst(2027, 1, 1))));
        let q = p("지난달");
        assert_eq!((q.since, q.until), (Some(kst(2026, 11, 1)), Some(kst(2026, 12, 1))));
        let q = p("작년");
        assert_eq!((q.since, q.until), (Some(kst(2025, 1, 1)), Some(kst(2026, 1, 1))));
        let q = p("최근7일");
        assert_eq!((q.since, q.until), (Some(kst(2026, 12, 5)), Some(kst(2026, 12, 12))));
        assert_eq!(q.chips[0].label, "최근 7일");
        let q = p("최근 7일 견적");
        assert_eq!(q.since, Some(kst(2026, 12, 5)));
        assert_eq!(q.text, "견적");
        let q = p("최근3개월");
        assert_eq!(q.since, Some(kst(2026, 9, 12)));
        assert_eq!(p("최근2주").since, Some(kst(2026, 11, 28)));
    }

    #[test]
    fn date_key_values() {
        let q = p("날짜:2026-11");
        assert_eq!((q.since, q.until), (Some(kst(2026, 11, 1)), Some(kst(2026, 12, 1))));
        assert_eq!(q.chips[0].label, "2026년 11월");
        assert_eq!(p("날짜:2026년11월").since, Some(kst(2026, 11, 1)));
        assert_eq!(p("기간:11월").since, Some(kst(2026, 11, 1)));
        let q = p("date:2025");
        assert_eq!((q.since, q.until), (Some(kst(2025, 1, 1)), Some(kst(2026, 1, 1))));
        let q = p("날짜:2026.2.29");
        assert!(!q.is_active(), "invalid day stays text");
        let q = p("날짜:2028-02-29");
        assert_eq!((q.since, q.until), (Some(kst(2028, 2, 29)), Some(kst(2028, 3, 1))));
        assert!(!p("날짜:13월").is_active());
        // Two date filters intersect.
        let q = p("이번달 최근7일");
        assert_eq!((q.since, q.until), (Some(kst(2026, 12, 5)), Some(kst(2026, 12, 12))));
        assert_eq!(q.chips[0].label, "이번 달 · 최근 7일");
    }

    #[test]
    fn folder_filters_and_quotes() {
        let q = p("폴더:위탁 정산");
        assert_eq!(q.folders, vec!["위탁"]);
        assert_eq!(q.text, "정산");
        let q = p("in:Downloads folder:\"마켓 상품\" 견적");
        assert_eq!(q.folders, vec!["downloads", "마켓 상품"]);
        assert_eq!(q.text, "견적");
        assert_eq!(q.chips.iter().map(|c| c.label.as_str()).collect::<Vec<_>>(), ["폴더: Downloads", "폴더: 마켓 상품"]);
        assert!(q.matches("pdf", 0.0, "Desktop/회사/03_마켓 상품 견적서/downloads"));
        assert!(!q.matches("pdf", 0.0, "Desktop/마켓 상품"));
    }

    #[test]
    fn chip_order_and_nfd_input() {
        let nfd = "폴더:위탁 최근7일 .pdf";
        let decomposed: String = nfd
            .chars()
            .flat_map(|c| {
                // decompose Hangul syllables to Jamo (like macOS filenames)
                let s = c as u32;
                if (0xAC00..=0xD7A3).contains(&s) {
                    let i = s - 0xAC00;
                    let (l, v, t) = (i / 588, (i % 588) / 28, i % 28);
                    let mut out = vec![char::from_u32(0x1100 + l).unwrap(), char::from_u32(0x1161 + v).unwrap()];
                    if t > 0 {
                        out.push(char::from_u32(0x11A7 + t).unwrap());
                    }
                    out
                } else {
                    vec![c]
                }
            })
            .collect();
        for q in [nfd.to_string(), decomposed] {
            let kinds: Vec<_> = p(&q).chips.iter().map(|c| c.kind.clone()).collect();
            assert_eq!(kinds, ["date", "folder"]);
        }
    }

    #[test]
    fn matches_checks_all_filters() {
        let q = ParsedQuery { exts: vec!["pdf".into()], ..p("오늘 폴더:위탁") };
        let t = kst(2026, 12, 11) + 100.0;
        assert!(q.matches("PDF", t, "OneDrive/02.위탁"));
        assert!(!q.matches("xlsx", t, "OneDrive/02.위탁"));
        assert!(!q.matches("pdf", t - 86_400.0, "OneDrive/02.위탁"));
        assert!(!q.matches("pdf", t, "Downloads"));
    }

    #[test]
    fn filtered_instant_search_on_real_db() {
        use crate::models::{AppEntryInput, InstantSearchRequest};
        use crate::parser;
        use std::fs;
        use std::time::{Duration, SystemTime};

        let home = std::env::temp_dir().join(format!("bbama_filters_{}", std::process::id()));
        let _ = fs::remove_dir_all(&home);
        let day = Duration::from_secs(86_400);
        let files: [(&str, &str, Duration); 5] = [
            ("02.위탁/정산_거래처.md", "# 정산\n\n정산 금액 정리\n", day),
            ("02.위탁/정산_예전.txt", "정산 예전 기록\n", day * 400),
            ("01.매출/정산_매출.csv", "항목,정산\n가,1\n", Duration::ZERO),
            ("01.매출/memo.md", "# Memo\n\n이번 달 정산 메모\n", day * 2),
            ("Downloads/견적.md", "# 견적\n\n견적서\n", Duration::ZERO),
        ];
        let mut db = Database::open_in_memory().unwrap();
        let mut ids = std::collections::HashMap::new();
        for (rel, body, age) in files {
            let path = home.join(rel);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(&path, body).unwrap();
            let f = fs::File::options().write(true).open(&path).unwrap();
            f.set_modified(SystemTime::now() - age).unwrap();
            drop(f);
            let parsed = parser::markdown::parse_native_file(&path, &home).unwrap();
            ids.insert(rel, db.upsert_parsed_document(&parsed).unwrap().doc_id);
        }
        let failed = home.join("BrokenOnly/unparsed.pdf");
        fs::create_dir_all(failed.parent().unwrap()).unwrap();
        fs::write(&failed, b"fixture").unwrap();
        db.mark_parse_failed(&crate::models::ParseFailureInput {
            path: failed.to_string_lossy().into_owned(),
            home_path: home.to_string_lossy().into_owned(),
            error: "fixture".into(),
        }).unwrap();
        let run = |q: &str| {
            instant::instant_search(
                &db,
                &InstantSearchRequest {
                    include_folders: true,
                    query: q.into(),
                    utc_offset_secs: Some(KST),
                    apps: vec![AppEntryInput {
                        name: "정산앱".into(),
                        localized_name: None,
                        path: "/Applications/정산앱.app".into(),
                        bundle_id: String::new(),
                        launch_count: 0,
                    }],
                    limit: 12,
                },
            )
            .unwrap()
        };
        let doc_ids = |r: &InstantSearchResponse| -> Vec<i64> {
            r.items
                .iter()
                .map(|it| match it {
                    InstantItem::Document { doc_id, .. } => *doc_id,
                    other => panic!("filtered search returned a non-document item: {other:?}"),
                })
                .collect()
        };
        let set = |v: Vec<i64>| v.into_iter().collect::<std::collections::HashSet<_>>();
        let want = |names: &[&str]| names.iter().map(|n| ids[n]).collect::<std::collections::HashSet<_>>();

        for query in [".pdf 폴더:BrokenOnly", "폴더:BrokenOnly unparsed", "오늘 unparsed"] {
            assert!(run(query).items.is_empty(), "{query}");
        }
        assert!(run("오늘 + 1일").items.iter().any(|r| matches!(r, InstantItem::Calculator { .. })));
        assert!(!run("오늘 계약서").filters.is_empty());

        // Unfiltered: apps + documents as before, no chips.
        let r = run("정산");
        assert!(r.filters.is_empty());
        assert!(r.items.iter().any(|it| matches!(it, InstantItem::App { .. })));

        // Extension-only: the core extension filter, no chips from this module.
        let r = run(".md 정산");
        assert_eq!(set(doc_ids(&r)), want(&["02.위탁/정산_거래처.md", "01.매출/memo.md"]));
        assert!(r.filters.is_empty());

        // Extension + date: both apply, date chip only.
        let r = run(".md 최근7일 정산");
        assert_eq!(set(doc_ids(&r)), want(&["02.위탁/정산_거래처.md", "01.매출/memo.md"]));
        assert_eq!(r.filters.iter().map(|c| c.kind.as_str()).collect::<Vec<_>>(), ["date"]);
        let r = run(".csv 최근7일 폴더:매출");
        assert_eq!(doc_ids(&r), vec![ids["01.매출/정산_매출.csv"]]);

        let r = run("폴더:위탁 정산");
        assert_eq!(set(doc_ids(&r)), want(&["02.위탁/정산_거래처.md", "02.위탁/정산_예전.txt"]));

        let r = run("최근7일 정산");
        assert_eq!(
            set(doc_ids(&r)),
            want(&["02.위탁/정산_거래처.md", "01.매출/정산_매출.csv", "01.매출/memo.md"])
        );

        // Korean type key → extension words (엑셀 = xlsx/xls like the chip, so the csv is out).
        let r = run("엑셀: 정산");
        assert!(r.items.iter().all(|it| matches!(it, InstantItem::Document { ext, .. } if ext == "xlsx" || ext == "xls")));
        let r = run("ext:csv 정산");
        assert_eq!(doc_ids(&r), vec![ids["01.매출/정산_매출.csv"]]);

        // Filter-only: newest first.
        let r = run("폴더:위탁");
        assert_eq!(doc_ids(&r), vec![ids["02.위탁/정산_거래처.md"], ids["02.위탁/정산_예전.txt"]]);
        assert!(!r.suggest_ai);

        // No match → empty list, AI suggested; filter + unknown words.
        let r = run(".pdf 폴더:위탁 정산");
        assert!(r.items.is_empty() && r.suggest_ai);

        // Stopword-only text behaves like a filter-only listing.
        let r = run("최근7일 파일");
        assert_eq!(doc_ids(&r).len(), 4);

        // FFI JSON: chips serialized, omitted when none.
        let json = serde_json::to_string(&run(".md 최근7일 정산")).unwrap();
        assert!(json.contains("\"filters\":[{\"kind\":\"date\""));
        assert!(!serde_json::to_string(&run(".md 정산")).unwrap().contains("\"filters\":"));
        assert!(!serde_json::to_string(&run("정산")).unwrap().contains("\"filters\":"));
        let _ = fs::remove_dir_all(&home);
    }
}
