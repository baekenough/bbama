use rusqlite::{OptionalExtension, Transaction, params};
use std::path::Path;

use crate::db::{Database, DbResult, format_unix_date, graph, now_unix, storage};
use crate::models::{
    DocumentSummaryDto, DocumentTextDto, DocumentTextSection, EntityInput, ParseFailureInput, ParsedDocInput, PendingCardDoc,
    SaveMemoryCardsRequest, UpsertResult,
};
use crate::scanner::walker::{hash_file_blake3, is_dataless_metadata, placeholder_fingerprint};
use crate::search::hangul::normalize_hangul_nfc;

impl Database {
    pub fn upsert_parsed_document(&mut self, input: &ParsedDocInput) -> DbResult<UpsertResult> {
        let path = Path::new(&input.path);
        let meta = std::fs::metadata(path)?;
        let file_size = meta.len() as i64;
        let mtime = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|d| d.as_secs_f64())
            .unwrap_or_else(now_unix);
        // Never read a cloud placeholder (that downloads it): use a metadata fingerprint instead.
        let content_hash = if is_dataless_metadata(&meta) {
            placeholder_fingerprint(path, meta.len(), mtime)
        } else {
            hash_file_blake3(path)?
        };

        let filename = normalize_hangul_nfc(
            path.file_name()
                .and_then(|s| s.to_str())
                .unwrap_or("unknown"),
        );
        let ext = path
            .extension()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_lowercase();
        let folder_path =
            normalize_hangul_nfc(&relative_folder_path(path, Path::new(&input.home_path)));
        let toc_text = normalize_hangul_nfc(&input.toc.join(" > "));
        let preview_text = normalize_hangul_nfc(&truncate_chars(&input.preview, 800));
        let title = input.title.as_deref().map(normalize_hangul_nfc);
        let now = now_unix();

        let tx = self.conn.transaction()?;

        tx.execute(
            "INSERT INTO documents (
                path, filename, folder_path, ext, file_size, mtime, content_hash,
                title, toc_text, preview_text, has_tables, parse_status, parse_error, indexed_at
            ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, 'ok', NULL, ?12)
            ON CONFLICT(path) DO UPDATE SET
                filename = excluded.filename,
                folder_path = excluded.folder_path,
                ext = excluded.ext,
                file_size = excluded.file_size,
                mtime = excluded.mtime,
                content_hash = excluded.content_hash,
                title = excluded.title,
                toc_text = excluded.toc_text,
                preview_text = excluded.preview_text,
                has_tables = excluded.has_tables,
                parse_status = 'ok',
                parse_error = NULL,
                indexed_at = excluded.indexed_at",
            params![
                input.path,
                filename,
                folder_path,
                ext,
                file_size,
                mtime,
                content_hash,
                title,
                toc_text,
                preview_text,
                if input.has_tables { 1 } else { 0 },
                now,
            ],
        )?;

        let doc_id: i64 = tx.query_row(
            "SELECT id FROM documents WHERE path = ?1",
            params![input.path],
            |row| row.get(0),
        )?;

        let sections: Vec<_> = input
            .sections
            .iter()
            .enumerate()
            .map(|(idx, sec)| {
                (
                    idx as i64,
                    normalize_hangul_nfc(&sec.heading_path),
                    normalize_hangul_nfc(&sec.content),
                    sec.has_table,
                )
            })
            .collect();
        storage::store(&tx, doc_id, &sections)?;

        graph::link_folder_nodes(&tx, doc_id, &folder_path)?;

        // Clear stale summaries and graph links before rebuilding the index, even
        // when the replacement has no cached card or is no longer eligible for AI.
        let eligible: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM ai_documents WHERE id = ?1)",
            [doc_id],
            |r| r.get(0),
        )?;
        if tx.execute(
            "DELETE FROM memory_cards WHERE doc_id = ?1 AND (NOT ?2 OR content_hash != ?3)",
            params![doc_id, eligible, content_hash],
        )? > 0 || !eligible {
            graph::replace_entity_nodes(&tx, doc_id, &[])?;
        }
        let card_reused = eligible && try_restore_card_from_hash_cache(&tx, doc_id, &content_hash, now)?;

        index_sections(&tx, doc_id, sections)?;
        storage::changed(&tx, 1)?;
        tx.commit()?;
        if card_reused {
            self.bump_meta_i64("hash_card_reuses", 1)?;
        }

        Ok(UpsertResult {
            doc_id,
            card_reused_from_hash: card_reused,
        })
    }

    pub fn mark_parse_failed(&mut self, input: &ParseFailureInput) -> DbResult<()> {
        let path = Path::new(&input.path);
        let (file_size, mtime) = std::fs::metadata(path)
            .map(|m| {
                let mt = m
                    .modified()
                    .ok()
                    .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                    .map(|d| d.as_secs_f64())
                    .unwrap_or_else(now_unix);
                (m.len() as i64, mt)
            })
            .unwrap_or((0, now_unix()));

        let filename = normalize_hangul_nfc(
            path.file_name()
                .and_then(|s| s.to_str())
                .unwrap_or("unknown"),
        );
        let ext = path
            .extension()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_lowercase();
        let folder_path =
            normalize_hangul_nfc(&relative_folder_path(path, Path::new(&input.home_path)));
        let now = now_unix();

        let tx = self.conn.transaction()?;
        tx.execute(
            "INSERT INTO documents (
                path, filename, folder_path, ext, file_size, mtime, content_hash,
                parse_status, parse_error, indexed_at
            ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, '', 'failed', ?7, ?8)
            ON CONFLICT(path) DO UPDATE SET
                file_size = excluded.file_size,
                mtime = excluded.mtime,
                content_hash = '', title = NULL, toc_text = NULL, preview_text = NULL, has_tables = 0,
                parse_status = 'failed',
                parse_error = excluded.parse_error,
                indexed_at = excluded.indexed_at",
            params![
                input.path,
                filename,
                folder_path,
                ext,
                file_size,
                mtime,
                truncate_chars(&input.error, 400),
                now,
            ],
        )?;
        let id: i64 = tx.query_row("SELECT id FROM documents WHERE path = ?1", [&input.path], |r| r.get(0))?;
        tx.execute("DELETE FROM document_sections WHERE doc_id = ?1", [id])?;
        tx.execute("DELETE FROM memory_cards WHERE doc_id = ?1", [id])?;
        tx.execute("DELETE FROM graph_edges WHERE doc_id = ?1", [id])?;
        tx.execute("DELETE FROM docs_fts WHERE rowid=?1", [id])?;
        tx.execute("DELETE FROM metadata_pairs WHERE rowid=?1", [id])?;
        storage::changed(&tx, 1)?;
        tx.commit()?;
        Ok(())
    }

    /// Returns the stored (extracted) text of one document, capped at `max_chars` characters.
    /// A missing id yields `found: false`; a document whose parse failed yields no sections.
    pub fn get_document_text(&self, doc_id: i64, max_chars: usize) -> DbResult<DocumentTextDto> {
        let row = self
            .conn
            .query_row(
                "SELECT id, path, filename, folder_path, ext, mtime, COALESCE(toc_text, ''),
                        parse_status, parse_error
                 FROM documents WHERE id = ?1",
                params![doc_id],
                |r| {
                    Ok(DocumentTextDto {
                        found: true,
                        doc_id: r.get(0)?,
                        path: r.get(1)?,
                        filename: r.get(2)?,
                        folder_path: r.get(3)?,
                        ext: r.get(4)?,
                        mtime: r.get(5)?,
                        toc_text: r.get(6)?,
                        parse_status: r.get(7)?,
                        parse_error: r.get(8)?,
                        ..Default::default()
                    })
                },
            )
            .optional()?;

        let Some(mut dto) = row else {
            return Ok(DocumentTextDto {
                found: false,
                doc_id,
                ..Default::default()
            });
        };
        dto.mtime_date = format_unix_date(dto.mtime);
        if dto.parse_status != "ok" {
            // Sections may be left over from an earlier successful parse; do not show stale text.
            return Ok(dto);
        }

        let mut budget = max_chars;
        for (_, heading, content, _) in storage::load(&self.conn, doc_id)? {
            let heading_chars = heading.chars().count();
            let content_chars = content.chars().count();
            dto.total_chars += heading_chars + content_chars;
            if dto.truncated {
                continue;
            }
            if heading_chars + content_chars <= budget {
                budget -= heading_chars + content_chars;
                dto.returned_chars += heading_chars + content_chars;
                dto.sections.push(DocumentTextSection { heading, content });
                continue;
            }
            // Cut inside this section (heading first, then as much content as fits).
            dto.truncated = true;
            let heading_kept = truncate_chars(&heading, budget);
            let heading_kept_chars = heading_kept.chars().count();
            let content_kept = truncate_chars(&content, budget - heading_kept_chars);
            let kept = heading_kept_chars + content_kept.chars().count();
            if kept > 0 {
                dto.returned_chars += kept;
                dto.sections.push(DocumentTextSection {
                    heading: heading_kept,
                    content: content_kept,
                });
            }
            budget = 0;
        }
        Ok(dto)
    }

    pub fn delete_document(&mut self, path: &str) -> DbResult<bool> {
        let doc_id: Option<i64> = self
            .conn
            .query_row(
                "SELECT id FROM documents WHERE path = ?1",
                params![path],
                |row| row.get(0),
            )
            .optional()?;

        if let Some(id) = doc_id {
            let tx = self.conn.transaction()?;
            tx.execute("DELETE FROM docs_fts WHERE rowid = ?1", params![id])?;
            tx.execute("DELETE FROM metadata_pairs WHERE rowid=?1", [id])?;
            tx.execute("DELETE FROM documents WHERE id = ?1", params![id])?;
            storage::changed(&tx, 1)?;
            tx.commit()?;
            Ok(true)
        } else {
            Ok(false)
        }
    }

    /// Next documents that need a memory card, newest first.
    /// Documents under `excluded_dirs` (folders the user never wants sent to AI) are skipped here,
    /// inside the query loop, so they never fill a batch: otherwise a batch made only of excluded
    /// documents would come back on every call and card generation could never get past them.
    pub fn get_pending_card_batch(
        &self,
        limit: i32,
        excluded_dirs: &[String],
    ) -> DbResult<Vec<PendingCardDoc>> {
        let mut excluded = crate::search::ai_privacy::Exclusions::new(excluded_dirs);
        let limit = limit.max(1) as usize;
        // No SQL LIMIT when filtering: rows are stepped lazily and we stop once `limit` are kept.
        let sql_limit: i64 = if excluded.is_empty() { limit as i64 } else { -1 };
        let mut stmt = self.conn.prepare(
            "SELECT d.id, d.filename, d.folder_path, d.ext, d.mtime,
                    COALESCE(d.toc_text, ''), COALESCE(d.preview_text, ''), d.content_hash, d.path
             FROM ai_documents d
             LEFT JOIN memory_cards mc ON mc.doc_id = d.id
             WHERE d.parse_status = 'ok'
               AND (mc.doc_id IS NULL OR mc.content_hash != d.content_hash)
             ORDER BY d.mtime DESC
             LIMIT ?1",
        )?;
        let mut rows = stmt.query(params![sql_limit])?;
        let mut out = Vec::new();
        while let Some(row) = rows.next()? {
            if out.len() >= limit {
                break;
            }
            let path: String = row.get(8)?;
            if excluded.excludes(&path) {
                continue;
            }
            let mtime: f64 = row.get(4)?;
            out.push(PendingCardDoc {
                doc_id: row.get(0)?,
                filename: row.get(1)?,
                folder_path: row.get(2)?,
                ext: row.get(3)?,
                mtime_date: format_unix_date(mtime),
                toc_text: row.get(5)?,
                preview_text: row.get(6)?,
                content_hash: row.get(7)?,
            });
        }
        Ok(out)
    }

    pub fn save_memory_cards(&mut self, req: &SaveMemoryCardsRequest) -> DbResult<usize> {
        let now = now_unix();
        let tx = self.conn.transaction()?;
        let mut saved = 0usize;

        for card in &req.cards {
            let hash: Option<String> = tx
                .query_row(
                    "SELECT content_hash FROM ai_documents WHERE id = ?1",
                    params![card.doc_id],
                    |row| row.get(0),
                )
                .optional()?;

            let Some(content_hash) = hash else {
                continue;
            };

            let tags_joined = card
                .colloquial_tags
                .iter()
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .collect::<Vec<_>>()
                .join(", ");

            tx.execute(
                "INSERT INTO memory_cards (
                    doc_id, content_hash, one_line_summary, colloquial_tags,
                    doc_type, period_hint, provider, generated_at
                ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
                ON CONFLICT(doc_id) DO UPDATE SET
                    content_hash = excluded.content_hash,
                    one_line_summary = excluded.one_line_summary,
                    colloquial_tags = excluded.colloquial_tags,
                    doc_type = excluded.doc_type,
                    period_hint = excluded.period_hint,
                    provider = excluded.provider,
                    generated_at = excluded.generated_at",
                params![
                    card.doc_id,
                    content_hash,
                    card.one_line_summary.trim(),
                    tags_joined,
                    card.doc_type.trim(),
                    card.period_hint.trim(),
                    req.provider,
                    now,
                ],
            )?;

            let entities_json = serde_json::to_string(&card.entities)?;
            tx.execute(
                "INSERT INTO card_hash_cache (
                    content_hash, one_line_summary, colloquial_tags,
                    doc_type, period_hint, entities_json, provider, updated_at
                ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
                ON CONFLICT(content_hash) DO UPDATE SET
                    one_line_summary = excluded.one_line_summary,
                    colloquial_tags = excluded.colloquial_tags,
                    doc_type = excluded.doc_type,
                    period_hint = excluded.period_hint,
                    entities_json = excluded.entities_json,
                    provider = excluded.provider,
                    updated_at = excluded.updated_at",
                params![
                    content_hash,
                    card.one_line_summary.trim(),
                    tags_joined,
                    card.doc_type.trim(),
                    card.period_hint.trim(),
                    entities_json,
                    req.provider,
                    now,
                ],
            )?;

            graph::replace_entity_nodes(&tx, card.doc_id, &card.entities)?;
            rebuild_fts_for_doc(&tx, card.doc_id)?;
            saved += 1;
        }

        if saved > 0 {
            storage::changed(&tx, saved)?;
        }
        tx.commit()?;
        Ok(saved)
    }

    pub fn record_open(&self, doc_id: i64) -> DbResult<()> {
        let now = now_unix();
        self.conn.execute(
            "UPDATE documents SET open_count = open_count + 1, last_opened_at = ?1 WHERE id = ?2",
            params![now, doc_id],
        )?;
        Ok(())
    }

    pub fn get_documents_by_ids(&self, ids: &[i64]) -> DbResult<Vec<DocumentSummaryDto>> {
        let mut out = Vec::new();
        let mut stmt = self.conn.prepare(
            "SELECT d.id, d.path, d.filename, d.folder_path, d.ext, d.mtime,
                    mc.one_line_summary, d.toc_text
             FROM documents d
             LEFT JOIN memory_cards mc ON mc.doc_id = d.id
             WHERE d.id = ?1",
        )?;
        for id in ids {
            if let Some(doc) = stmt
                .query_row(params![id], |row| {
                    Ok(DocumentSummaryDto {
                        doc_id: row.get(0)?,
                        path: row.get(1)?,
                        filename: row.get(2)?,
                        folder_path: row.get(3)?,
                        ext: row.get(4)?,
                        mtime: row.get(5)?,
                        one_line_summary: row.get(6)?,
                        toc_text: row.get(7)?,
                    })
                })
                .optional()?
            {
                out.push(doc);
            }
        }
        Ok(out)
    }
}

fn try_restore_card_from_hash_cache(
    tx: &Transaction<'_>,
    doc_id: i64,
    content_hash: &str,
    now: f64,
) -> DbResult<bool> {
    // Already up-to-date?
    let existing_hash: Option<String> = tx
        .query_row(
            "SELECT content_hash FROM memory_cards WHERE doc_id = ?1",
            params![doc_id],
            |row| row.get(0),
        )
        .optional()?;
    if existing_hash.as_deref() == Some(content_hash) {
        return Ok(false);
    }

    let cached: Option<(String, String, String, String, String, String)> = tx
        .query_row(
            "SELECT one_line_summary, colloquial_tags, doc_type, period_hint, entities_json, provider
             FROM card_hash_cache
             WHERE content_hash = ?1",
            params![content_hash],
            |row| {
                Ok((
                    row.get(0)?,
                    row.get(1)?,
                    row.get(2)?,
                    row.get(3)?,
                    row.get(4)?,
                    row.get(5)?,
                ))
            },
        )
        .optional()?;

    let Some((summary, tags, doc_type, period_hint, entities_json, provider)) = cached else {
        return Ok(false);
    };

    tx.execute(
        "INSERT INTO memory_cards (
            doc_id, content_hash, one_line_summary, colloquial_tags,
            doc_type, period_hint, provider, generated_at
        ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
        ON CONFLICT(doc_id) DO UPDATE SET
            content_hash = excluded.content_hash,
            one_line_summary = excluded.one_line_summary,
            colloquial_tags = excluded.colloquial_tags,
            doc_type = excluded.doc_type,
            period_hint = excluded.period_hint,
            provider = excluded.provider,
            generated_at = excluded.generated_at",
        params![
            doc_id,
            content_hash,
            summary,
            tags,
            doc_type,
            period_hint,
            provider,
            now,
        ],
    )?;

    if let Ok(entities) = serde_json::from_str::<Vec<EntityInput>>(&entities_json) {
        graph::replace_entity_nodes(tx, doc_id, &entities)?;
    }

    Ok(true)
}

pub fn rebuild_fts_for_doc(tx: &Transaction<'_>, doc_id: i64) -> DbResult<()> {
    index_sections(tx, doc_id, storage::load(tx, doc_id)?)
}

// Keep the exact heading/content order and 30k character budget of the legacy
// index. Embedded NULs terminate older trigram tokenizers; preserve them only
// in the source sections used by text preview.
pub(super) fn body_text(sections: &[storage::Section]) -> String {
    let mut out = String::new();
    let mut remaining = 30_000;
    for s in sections
        .iter()
        .flat_map(|(_, h, c, _)| [h, c])
        .filter(|s| !s.is_empty())
    {
        if remaining == 0 {
            break;
        }
        if !out.is_empty() {
            out.push('\n');
            remaining -= 1;
        }
        for ch in s.chars().take(remaining) {
            out.push(if ch == '\0' { ' ' } else { ch });
            remaining -= 1;
        }
    }
    out
}

pub(super) fn index_sections(
    tx: &Transaction<'_>,
    doc_id: i64,
    sections: Vec<storage::Section>,
) -> DbResult<()> {
    let row: Option<(String, String, String, String, String)> = tx
        .query_row(
            "SELECT d.filename, d.folder_path, COALESCE(d.toc_text, ''),
                    COALESCE(mc.one_line_summary, ''), COALESCE(mc.colloquial_tags, '')
             FROM documents d
             LEFT JOIN memory_cards mc ON mc.doc_id = d.id
             WHERE d.id = ?1 AND d.parse_status = 'ok'",
            params![doc_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
        )
        .optional()?;

    let Some((filename, folder_path, toc_text, summary, tags)) = row else {
        return Ok(());
    };

    let entities_text = graph::entities_text_for_doc(tx, doc_id)?;

    super::pairs::metadata(
        tx,
        doc_id,
        &[&filename, &folder_path, &toc_text, &summary, &tags],
    )?;
    let body = body_text(&sections);
    tx.prepare_cached(
        "INSERT OR REPLACE INTO docs_fts (
            rowid, filename, folder_path, toc_text,
            one_line_summary, colloquial_tags, entities_text, body_text
        ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
    )?
    .execute(params![
        doc_id,
        filename.replace('\0', " "),
        folder_path.replace('\0', " "),
        toc_text.replace('\0', " "),
        summary.replace('\0', " "),
        tags.replace('\0', " "),
        entities_text.replace('\0', " "),
        body
    ])?;
    Ok(())
}

pub fn relative_folder_path(file_path: &Path, home_path: &Path) -> String {
    let parent = file_path.parent().unwrap_or(Path::new(""));
    let rel = parent.strip_prefix(home_path).unwrap_or(parent);
    let s = rel.to_string_lossy().trim_matches('/').to_string();
    if s.is_empty() {
        "~".to_string()
    } else {
        s
    }
}

pub fn truncate_chars(s: &str, max_chars: usize) -> String {
    if s.chars().count() <= max_chars {
        s.to_string()
    } else {
        s.chars().take(max_chars).collect()
    }
}

#[cfg(test)]
mod card_invalidation {
    use super::*;
    use crate::models::MemoryCardInput;

    #[test]
    fn locking_removes_card_and_rejects_late_responses() {
        let dir = std::env::temp_dir().join(format!("bbama-locked-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("sample.md");
        std::fs::write(&path, "prior body").unwrap();
        let mut db = Database::open_in_memory().unwrap();
        let mut input = crate::parser::markdown::parse_native_file(&path, &dir).unwrap();
        let id = db.upsert_parsed_document(&input).unwrap().doc_id;
        let req = SaveMemoryCardsRequest {
            provider: "test".into(),
            cards: vec![MemoryCardInput {
                doc_id: id,
                one_line_summary: "prior summary".into(),
                colloquial_tags: vec!["prior tag".into()],
                doc_type: String::new(),
                period_hint: String::new(),
                entities: vec![EntityInput { kind: "topic".into(), name: "prior entity".into() }],
            }],
        };
        assert_eq!(db.save_memory_cards(&req).unwrap(), 1);
        input.preview = "🔒 암호 걸린 파일 · 파일명으로만 검색".into();
        input.sections.clear();
        // Even an unchanged hash must not restore a cached summary.
        assert!(!db.upsert_parsed_document(&input).unwrap().card_reused_from_hash);
        assert_eq!(db.save_memory_cards(&req).unwrap(), 0);
        for query in [
            "SELECT count(*) FROM memory_cards",
            "SELECT count(*) FROM graph_edges WHERE relation != 'in_folder'",
            "SELECT count(*) FROM ai_documents",
        ] {
            assert_eq!(db.conn.query_row(query, [], |r| r.get::<_, i64>(0)).unwrap(), 0);
        }
        std::fs::remove_file(path).unwrap();
        std::fs::remove_dir(dir).unwrap();
    }
}
