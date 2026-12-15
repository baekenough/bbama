pub mod documents;
pub mod graph;
pub(crate) mod pairs;
mod storage;
#[cfg(test)]
mod storage_tests;

use rusqlite::{Connection, OptionalExtension, params};
use std::path::{Path, PathBuf};
use thiserror::Error;

use crate::models::{CoreStats, FailedDocumentDto};

#[derive(Debug, Error)]
pub enum DbError {
    #[error("sqlite error: {0}")]
    Sqlite(#[from] rusqlite::Error),
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
    #[error("json error: {0}")]
    Json(#[from] serde_json::Error),
    #[error("invalid input: {0}")]
    Invalid(String),
}

pub type DbResult<T> = Result<T, DbError>;

#[cfg(test)]
mod retry_legacy_doc_tests {
    use super::Database;
    use crate::models::ParseFailureInput;

    #[test]
    fn failed_doc_and_rtf_are_requeued_once() {
        let dir = std::env::temp_dir().join(format!("bbama-retry-doc-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let db_path = dir.join("index.db");
        let _ = std::fs::remove_file(&db_path);
        let mk = |name: &str| {
            let p = dir.join(name);
            std::fs::write(&p, b"x").unwrap();
            p.to_string_lossy().to_string()
        };
        let doc = mk("old.doc");
        let rtf = mk("memo.rtf");
        let pdf = mk("locked.pdf");
        {
            let mut db = Database::open(&db_path).unwrap();
            for (p, e) in [
                (&doc, "FileHeader 스트림 없음"),
                (&rtf, "지원하지 않는 파일 형식입니다."),
                (&pdf, "암호로 보호된 PDF 파일입니다"),
            ] {
                db.mark_parse_failed(&ParseFailureInput {
                    path: p.clone(),
                    home_path: dir.to_string_lossy().to_string(),
                    error: e.into(),
                })
                .unwrap();
            }
            // The rows were written after this database's one-time migration ran: rewind it.
            db.conn
                .execute("DELETE FROM app_meta WHERE key = 'retry_legacy_doc_v1'", [])
                .unwrap();
        }
        let mtime = |db: &Database, p: &str| -> f64 {
            db.conn
                .query_row("SELECT mtime FROM documents WHERE path = ?1", [p], |r| r.get(0))
                .unwrap()
        };
        let db = Database::open(&db_path).unwrap();
        assert_eq!(mtime(&db, &doc), 0.0);
        assert_eq!(mtime(&db, &rtf), 0.0);
        assert!(mtime(&db, &pdf) > 0.0, "other failures stay skipped");
        db.conn
            .execute("UPDATE documents SET mtime = 5 WHERE path = ?1", [&doc])
            .unwrap();
        drop(db);

        // Runs only once: a file that fails again is not re-queued on every launch.
        let db = Database::open(&db_path).unwrap();
        assert_eq!(mtime(&db, &doc), 5.0);
        let _ = std::fs::remove_dir_all(&dir);
    }
}

pub struct Database {
    pub conn: Connection,
    pub path: PathBuf,
    pub(crate) folders: std::cell::RefCell<crate::search::instant::folders::FolderCache>,
    pub(crate) filenames: std::cell::RefCell<crate::search::instant::FilenameCache>,
}

#[cfg(test)]
mod retry_locked_files_tests {
    use super::Database;
    use crate::models::ParseFailureInput;

    #[test]
    fn failed_locked_files_are_requeued_once() {
        let dir = std::env::temp_dir().join(format!("bbama-retry-locked-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let db_path = dir.join("index.db");
        let _ = std::fs::remove_file(&db_path);
        let mk = |name: &str| {
            let p = dir.join(name);
            std::fs::write(&p, b"x").unwrap();
            p.to_string_lossy().to_string()
        };
        let cases = [
            (mk("a.pdf"), "암호로 보호된 PDF 파일입니다 (PDF 열기 암호는 지원하지 않습니다)", true),
            (mk("b.xls"), "XLS 파일이 암호화되어 있어 파싱할 수 없습니다", true),
            (mk("c.xlsx"), "FileHeader 스트림 없음", true),
            (mk("d.hwp"), "FileHeader 스트림 없음", false),
            (mk("e.pdf"), "지원하지 않는 파일 형식입니다.", false),
        ];
        {
            let mut db = Database::open(&db_path).unwrap();
            for (p, e, _) in &cases {
                db.mark_parse_failed(&ParseFailureInput {
                    path: p.clone(),
                    home_path: dir.to_string_lossy().to_string(),
                    error: (*e).into(),
                })
                .unwrap();
            }
            // The rows were written after this database's one-time migration ran: rewind it.
            db.conn
                .execute("DELETE FROM app_meta WHERE key = 'retry_locked_files_v1'", [])
                .unwrap();
        }
        let mtime = |db: &Database, p: &str| -> f64 {
            db.conn
                .query_row("SELECT mtime FROM documents WHERE path = ?1", [p], |r| r.get(0))
                .unwrap()
        };
        let db = Database::open(&db_path).unwrap();
        for (p, e, requeued) in &cases {
            assert_eq!(mtime(&db, p) == 0.0, *requeued, "{p}: {e}");
        }
        db.conn
            .execute("UPDATE documents SET mtime = 5 WHERE path = ?1", [&cases[0].0])
            .unwrap();
        drop(db);

        // Runs only once.
        let db = Database::open(&db_path).unwrap();
        assert_eq!(mtime(&db, &cases[0].0), 5.0);
        let _ = std::fs::remove_dir_all(&dir);
    }
}

impl Database {
    pub fn open(path: impl AsRef<Path>) -> DbResult<Self> {
        let path = path.as_ref().to_path_buf();
        if let Some(parent) = path.parent() {
            if !parent.as_os_str().is_empty() {
                std::fs::create_dir_all(parent)?;
            }
        }
        let conn = Connection::open(&path)?;
        let db = Self {
            conn,
            path,
            folders: Default::default(),
            filenames: Default::default(),
        };
        db.configure_and_migrate()?;
        Ok(db)
    }

    #[cfg(test)]
    pub fn open_in_memory() -> DbResult<Self> {
        let conn = Connection::open_in_memory()?;
        let db = Self {
            conn,
            path: PathBuf::from(":memory:"),
            folders: Default::default(),
            filenames: Default::default(),
        };
        db.configure_and_migrate()?;
        Ok(db)
    }

    fn configure_and_migrate(&self) -> DbResult<()> {
        storage::needs_migration(&self.conn)?;
        self.conn.execute_batch(
            "
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;
            PRAGMA foreign_keys = ON;
            PRAGMA temp_store = MEMORY;
            PRAGMA busy_timeout = 5000;",
        )?;
        // Recheck under the writer lock. All schema changes, including new
        // indexes on legacy tables and the NFC repair, must roll back together.
        let tx = rusqlite::Transaction::new_unchecked(
            &self.conn,
            rusqlite::TransactionBehavior::Immediate,
        )?;
        let migrate = storage::needs_migration(&tx)?;
        tx.execute_batch(
            "
            CREATE TABLE IF NOT EXISTS documents (
                id              INTEGER PRIMARY KEY AUTOINCREMENT,
                path            TEXT NOT NULL UNIQUE,
                filename        TEXT NOT NULL,
                folder_path     TEXT NOT NULL,
                ext             TEXT NOT NULL,
                file_size       INTEGER NOT NULL,
                mtime           REAL NOT NULL,
                content_hash    TEXT NOT NULL,
                title           TEXT,
                toc_text        TEXT,
                preview_text    TEXT,
                has_tables      INTEGER NOT NULL DEFAULT 0,
                parse_status    TEXT NOT NULL DEFAULT 'ok',
                parse_error     TEXT,
                open_count      INTEGER NOT NULL DEFAULT 0,
                last_opened_at  REAL,
                indexed_at      REAL NOT NULL
            );

            CREATE INDEX IF NOT EXISTS idx_documents_folder ON documents(folder_path);
            CREATE INDEX IF NOT EXISTS idx_documents_ext ON documents(ext);
            CREATE INDEX IF NOT EXISTS idx_documents_mtime ON documents(mtime DESC);
            CREATE INDEX IF NOT EXISTS idx_documents_status ON documents(parse_status);

            CREATE INDEX IF NOT EXISTS idx_documents_copies ON documents(content_hash)
                WHERE parse_status='ok' AND file_size > 0;
            CREATE INDEX IF NOT EXISTS idx_documents_recent
                ON documents(COALESCE(last_opened_at, 0) DESC, mtime DESC) WHERE parse_status='ok';

            CREATE TABLE IF NOT EXISTS memory_cards (
                doc_id            INTEGER PRIMARY KEY REFERENCES documents(id) ON DELETE CASCADE,
                content_hash      TEXT NOT NULL,
                one_line_summary  TEXT NOT NULL,
                colloquial_tags   TEXT NOT NULL,
                doc_type          TEXT NOT NULL DEFAULT '',
                period_hint       TEXT NOT NULL DEFAULT '',
                provider          TEXT NOT NULL,
                generated_at      REAL NOT NULL
            );

            CREATE TABLE IF NOT EXISTS graph_nodes (
                id              INTEGER PRIMARY KEY AUTOINCREMENT,
                kind            TEXT NOT NULL,
                name            TEXT NOT NULL,
                UNIQUE(kind, name)
            );

            CREATE INDEX IF NOT EXISTS idx_graph_nodes_name ON graph_nodes(name);

            CREATE TABLE IF NOT EXISTS graph_edges (
                doc_id          INTEGER NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
                node_id         INTEGER NOT NULL REFERENCES graph_nodes(id) ON DELETE CASCADE,
                relation        TEXT NOT NULL,
                weight          REAL NOT NULL DEFAULT 1.0,
                PRIMARY KEY (doc_id, node_id, relation)
            );

            CREATE INDEX IF NOT EXISTS idx_graph_edges_node ON graph_edges(node_id);

            CREATE TABLE IF NOT EXISTS app_meta (
                key             TEXT PRIMARY KEY,
                value           TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS ai_search_cache (
                cache_key       TEXT PRIMARY KEY,
                norm_query      TEXT NOT NULL,
                provider        TEXT NOT NULL,
                model           TEXT NOT NULL,
                catalog_version INTEGER NOT NULL,
                response_json   TEXT NOT NULL,
                hit_count       INTEGER NOT NULL DEFAULT 0,
                created_at      REAL NOT NULL,
                last_hit_at     REAL NOT NULL
            );

            CREATE INDEX IF NOT EXISTS idx_ai_cache_last_hit ON ai_search_cache(last_hit_at ASC);

            CREATE TABLE IF NOT EXISTS card_hash_cache (
                content_hash      TEXT PRIMARY KEY,
                one_line_summary  TEXT NOT NULL,
                colloquial_tags   TEXT NOT NULL,
                doc_type          TEXT NOT NULL DEFAULT '',
                period_hint       TEXT NOT NULL DEFAULT '',
                entities_json     TEXT NOT NULL DEFAULT '[]',
                provider          TEXT NOT NULL,
                updated_at        REAL NOT NULL
            );
            ",
        )?;

        self.conn.execute(
            "INSERT OR IGNORE INTO app_meta (key, value) VALUES ('catalog_version', '1')",
            [],
        )?;
        self.conn.execute(
            "INSERT OR IGNORE INTO app_meta (key, value) VALUES ('hash_card_reuses', '0')",
            [],
        )?;
        if migrate {
            storage::migrate(&tx)?;
        }
        self.conn.execute_batch(
            "
            -- Shared by AI search, card generation and late card writes. Keep in sync
            -- with LockedFileDetector.previewMarker. Local search still uses documents.
            CREATE TEMP VIEW IF NOT EXISTS ai_documents AS
                SELECT * FROM documents
                WHERE parse_status = 'ok'
                  AND COALESCE(preview_text, '') != '🔒 암호 걸린 파일 · 파일명으로만 검색'
                  AND ext NOT IN ('jpg', 'jpeg', 'png', 'heic', 'heif', 'tif', 'tiff', 'webp')
                  AND NOT EXISTS (
                      SELECT 1 FROM document_sections s WHERE s.doc_id = documents.id AND s.is_ocr
                  );",
        )?;
        // One-time: password-protected files used to stay failed (encrypted Office files even
        // with a misleading "FileHeader 스트림 없음"). They are now indexed by name with a lock
        // note, so give those failures one more try (mtime 0 never matches the real file).
        if self.get_meta_i64("retry_locked_files_v1", 0)? < 1 {
            self.conn.execute(
                "UPDATE documents SET mtime = 0 WHERE parse_status = 'failed' AND (
                    parse_error LIKE '암호로 보호된%'
                    OR parse_error LIKE '%파일이 암호화되어 있어%'
                    OR parse_error LIKE '배포용으로 암호화된%'
                    OR (parse_error = 'FileHeader 스트림 없음'
                        AND ext IN ('xlsx', 'xlsm', 'docx', 'pptx', 'doc', 'xls', 'ppt')))",
                [],
            )?;
            self.bump_meta_i64("retry_locked_files_v1", 1)?;
        }
        self.conn.execute(
            "INSERT OR IGNORE INTO app_meta (key, value) VALUES ('ai_cache_total_hits', '0')",
            [],
        )?;
        // One-time: old Word (.doc) and RTF files always failed before the app read them with
        // textutil. The scanner skips unchanged failed files, so give them one more try
        // (mtime 0 never matches the real file).
        if self.get_meta_i64("retry_legacy_doc_v1", 0)? < 1 {
            self.conn.execute(
                "UPDATE documents SET mtime = 0 WHERE parse_status = 'failed' AND ext IN ('doc', 'rtf')",
                [],
            )?;
            self.bump_meta_i64("retry_legacy_doc_v1", 1)?;
        }
        self.migrate_nfd_to_nfc_if_needed(&tx)?;
        // One-time: image-heavy .xlsx files used to fail kordoc's ZIP entry/size guards. The
        // worker now drops images before parsing, so give those failures one more try (the
        // scanner skips unchanged failed files, and mtime 0 never matches the real file).
        if self.get_meta_i64("retry_large_xlsx_v1", 0)? < 1 {
            self.conn.execute(
                "UPDATE documents SET mtime = 0
                 WHERE parse_status = 'failed' AND ext = 'xlsx'
                   AND (parse_error LIKE 'ZIP 엔트리 수 초과%' OR parse_error LIKE 'ZIP 비압축 크기 초과%')",
                [],
            )?;
            self.bump_meta_i64("retry_large_xlsx_v1", 1)?;
        }
        tx.commit()?;
        Ok(())
    }

    fn migrate_nfd_to_nfc_if_needed(&self, tx: &rusqlite::Transaction<'_>) -> DbResult<()> {
        if self.get_meta_i64("nfc_migrated_v1", 0)? >= 1 {
            return Ok(());
        }
        let rows: Vec<(i64, String, String)> = {
            let mut stmt = self
                .conn
                .prepare("SELECT id, filename, folder_path FROM documents")?;
            let mapped = stmt.query_map([], |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                ))
            })?;
            mapped.collect::<Result<Vec<_>, _>>()?
        };

        let mut changed_ids = Vec::new();
        for (id, fname, fpath) in rows {
            let nf = crate::search::hangul::normalize_hangul_nfc(&fname);
            let np = crate::search::hangul::normalize_hangul_nfc(&fpath);
            if nf != fname || np != fpath {
                self.conn.execute(
                    "UPDATE documents SET filename = ?1, folder_path = ?2 WHERE id = ?3",
                    params![nf, np, id],
                )?;
                changed_ids.push((id, np));
            }
        }

        if !changed_ids.is_empty() {
            for (id, folder_path) in &changed_ids {
                graph::link_folder_nodes(tx, *id, folder_path)?;
                documents::rebuild_fts_for_doc(tx, *id)?;
            }
            self.bump_catalog_version()?;
        }

        self.conn.execute(
            "INSERT INTO app_meta (key, value) VALUES ('nfc_migrated_v1', '1')
             ON CONFLICT(key) DO UPDATE SET value = '1'",
            [],
        )?;
        Ok(())
    }

    pub fn get_meta_i64(&self, key: &str, default_val: i64) -> DbResult<i64> {
        let val: Option<String> = self
            .conn
            .query_row(
                "SELECT value FROM app_meta WHERE key = ?1",
                params![key],
                |row| row.get(0),
            )
            .optional()?;
        Ok(val
            .and_then(|v| v.parse::<i64>().ok())
            .unwrap_or(default_val))
    }

    pub fn bump_meta_i64(&self, key: &str, delta: i64) -> DbResult<i64> {
        let next = self.get_meta_i64(key, 0)? + delta;
        self.conn.execute(
            "INSERT INTO app_meta (key, value) VALUES (?1, ?2)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            params![key, next.to_string()],
        )?;
        Ok(next)
    }

    pub fn catalog_version(&self) -> DbResult<i64> {
        self.get_meta_i64("catalog_version", 1)
    }

    pub fn bump_catalog_version(&self) -> DbResult<i64> {
        self.bump_meta_i64("catalog_version", 1)
    }

    pub fn reset_index(&mut self) -> DbResult<()> {
        let tx = self.conn.transaction()?;
        tx.execute_batch(
            "
            INSERT INTO docs_fts(docs_fts) VALUES('delete-all');
            INSERT INTO metadata_pairs(metadata_pairs) VALUES('delete-all');
            DELETE FROM graph_edges;
            DELETE FROM graph_nodes;
            DELETE FROM memory_cards;
            DELETE FROM document_sections;
            DELETE FROM section_sets;
            INSERT INTO body_pairs(body_pairs) VALUES('delete-all');
            DELETE FROM documents;
            DELETE FROM ai_search_cache;
            ",
        )?;
        storage::changed(&tx, 0)?;
        tx.commit()?;
        Ok(())
    }

    pub fn get_stats(&self) -> DbResult<CoreStats> {
        let total_documents: i64 =
            self.conn
                .query_row("SELECT COUNT(*) FROM documents", [], |r| r.get(0))?;
        let ok_documents: i64 = self.conn.query_row(
            "SELECT COUNT(*) FROM documents WHERE parse_status = 'ok'",
            [],
            |r| r.get(0),
        )?;
        let failed_documents: i64 = self.conn.query_row(
            "SELECT COUNT(*) FROM documents WHERE parse_status = 'failed'",
            [],
            |r| r.get(0),
        )?;
        let memory_card_count: i64 = self.conn.query_row(
            "SELECT COUNT(*) FROM memory_cards mc
             JOIN documents d ON d.id = mc.doc_id
             WHERE d.parse_status = 'ok' AND d.content_hash = mc.content_hash",
            [],
            |r| r.get(0),
        )?;
        let pending_card_count = (ok_documents - memory_card_count).max(0);
        let graph_node_count: i64 =
            self.conn
                .query_row("SELECT COUNT(*) FROM graph_nodes", [], |r| r.get(0))?;
        let graph_edge_count: i64 =
            self.conn
                .query_row("SELECT COUNT(*) FROM graph_edges", [], |r| r.get(0))?;
        let ai_cache_entries: i64 =
            self.conn
                .query_row("SELECT COUNT(*) FROM ai_search_cache", [], |r| r.get(0))?;
        let catalog_version = self.catalog_version()?;
        let ai_cache_total_hits = self.get_meta_i64("ai_cache_total_hits", 0)?;
        let hash_card_reuses = self.get_meta_i64("hash_card_reuses", 0)?;
        let db_size_bytes = std::fs::metadata(&self.path)
            .map(|m| m.len())
            .unwrap_or(0);

        Ok(CoreStats {
            total_documents,
            ok_documents,
            failed_documents,
            memory_card_count,
            pending_card_count,
            graph_node_count,
            graph_edge_count,
            catalog_version,
            ai_cache_entries,
            ai_cache_total_hits,
            hash_card_reuses,
            db_size_bytes,
        })
    }

    pub fn get_failed_documents(&self, limit: i32) -> DbResult<Vec<FailedDocumentDto>> {
        let mut stmt = self.conn.prepare(
            "SELECT path, filename, folder_path, COALESCE(parse_error, 'Unknown error'), indexed_at
             FROM documents
             WHERE parse_status = 'failed'
             ORDER BY indexed_at DESC
             LIMIT ?1",
        )?;
        let rows = stmt.query_map(params![limit.max(1)], |row| {
            Ok(FailedDocumentDto {
                path: row.get(0)?,
                filename: row.get(1)?,
                folder_path: row.get(2)?,
                error: row.get(3)?,
                indexed_at: row.get(4)?,
            })
        })?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row?);
        }
        Ok(out)
    }
}

pub fn now_unix() -> f64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

pub fn format_unix_date(ts: f64) -> String {
    // Convert Unix seconds to YYYY-MM-DD (UTC+9 KST approximation or UTC civil date)
    let secs = (ts as i64) + 9 * 3600;
    let days = secs.div_euclid(86_400);
    civil_from_days(days)
}

/// Howard Hinnant's algorithm for civil date from days since 1970-01-01.
pub fn civil_from_days(z: i64) -> String {
    let z = z + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = if m <= 2 { y + 1 } else { y };
    format!("{:04}-{:02}-{:02}", y, m, d)
}

#[cfg(test)]
mod retry_large_xlsx_tests {
    use super::Database;
    use crate::models::ParseFailureInput;

    #[test]
    fn failed_large_xlsx_are_requeued_once() {
        let dir = std::env::temp_dir().join(format!("bbama-retry-xlsx-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let db_path = dir.join("index.db");
        let _ = std::fs::remove_file(&db_path);
        let mk = |name: &str| {
            let p = dir.join(name);
            std::fs::write(&p, b"x").unwrap();
            p.to_string_lossy().to_string()
        };
        let big = mk("big.xlsx");
        let huge = mk("huge.xlsx");
        let locked = mk("locked.xlsx");
        let pdf = mk("other.pdf");
        {
            let mut db = Database::open(&db_path).unwrap();
            for (p, e) in [
                (&big, "ZIP 엔트리 수 초과: 948 (최대 500)"),
                (&huge, "ZIP 비압축 크기 초과: 324.9MB (최대 100MB)"),
                (&locked, "FileHeader 스트림 없음"),
                (&pdf, "ZIP 엔트리 수 초과: 600 (최대 500)"),
            ] {
                db.mark_parse_failed(&ParseFailureInput {
                    path: p.clone(),
                    home_path: dir.to_string_lossy().to_string(),
                    error: e.into(),
                })
                .unwrap();
            }
            // The rows were written after this database's one-time migration ran: rewind it.
            db.conn.execute("DELETE FROM app_meta WHERE key = 'retry_large_xlsx_v1'", []).unwrap();
        }
        let mtime = |db: &Database, p: &str| -> f64 {
            db.conn.query_row("SELECT mtime FROM documents WHERE path = ?1", [p], |r| r.get(0)).unwrap()
        };
        let db = Database::open(&db_path).unwrap();
        assert_eq!(mtime(&db, &big), 0.0);
        assert_eq!(mtime(&db, &huge), 0.0);
        assert!(mtime(&db, &locked) > 0.0, "other failures stay skipped");
        assert!(mtime(&db, &pdf) > 0.0, "only xlsx");
        assert_eq!(db.get_meta_i64("retry_large_xlsx_v1", 0).unwrap(), 1);
        drop(db);

        // Runs only once: a file that fails again is not re-queued on every launch.
        let db = Database::open(&db_path).unwrap();
        db.conn.execute("UPDATE documents SET mtime = 5 WHERE path = ?1", [&big]).unwrap();
        drop(db);
        let db = Database::open(&db_path).unwrap();
        assert_eq!(mtime(&db, &big), 5.0);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
