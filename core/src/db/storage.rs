//! Version 2 keeps one compressed copy of each distinct section list. FTS
//! contains positions and document sizes only; its rowid is documents.id.
use flate2::{Compression, read::ZlibDecoder, write::ZlibEncoder};
use rusqlite::{Connection, OptionalExtension, Transaction, params};
use std::io::{Read, Write};

use super::{Database, DbError, DbResult, documents};

pub type Section = (i64, String, String, bool);
const SCHEMA_VERSION: i64 = 2;

const SCHEMA: &str = "
    CREATE TABLE section_sets (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        digest BLOB NOT NULL UNIQUE,
        payload BLOB NOT NULL
    );
    CREATE TABLE document_sections (
        doc_id INTEGER PRIMARY KEY REFERENCES documents(id) ON DELETE CASCADE,
        is_ocr INTEGER NOT NULL,
        set_id INTEGER NOT NULL REFERENCES section_sets(id)
    );
    CREATE INDEX idx_section_references ON document_sections(set_id);
    CREATE TRIGGER release_sections AFTER DELETE ON document_sections BEGIN
        DELETE FROM section_sets WHERE id = OLD.set_id
            AND NOT EXISTS(SELECT 1 FROM document_sections WHERE set_id = OLD.set_id);
    END;
    CREATE VIRTUAL TABLE metadata_pairs USING fts5(
        terms, tokenize='ascii', detail=none, content='', contentless_delete=1
    );
    CREATE VIRTUAL TABLE body_pairs USING fts5(
        terms, tokenize='ascii', detail=none, content='', contentless_delete=1
    );
    CREATE VIRTUAL TABLE pair_vocab USING fts5vocab(body_pairs, 'instance');
    CREATE TRIGGER remove_pairs AFTER DELETE ON section_sets BEGIN
        DELETE FROM body_pairs WHERE rowid=OLD.id;
    END;
    CREATE VIRTUAL TABLE docs_fts USING fts5(
        filename, folder_path, toc_text, one_line_summary,
        colloquial_tags, entities_text, body_text,
        tokenize='trigram', content='', contentless_delete=1
    );
";

pub fn store(tx: &Transaction<'_>, doc_id: i64, sections: &[Section]) -> DbResult<()> {
    let data = serde_json::to_vec(sections)?;
    let digest = blake3::hash(&data);
    let existing: Option<i64> = tx
        .prepare_cached("SELECT id FROM section_sets WHERE digest=?1")?
        .query_row([digest.as_bytes()], |r| r.get(0))
        .optional()?;
    let id = match existing {
        Some(id) => id,
        None => {
            let mut encoder = ZlibEncoder::new(Vec::new(), Compression::new(3));
            encoder.write_all(&data)?;
            tx.prepare_cached("INSERT INTO section_sets(digest,payload) VALUES(?1,?2)")?
                .execute(params![digest.as_bytes(), encoder.finish()?])?;
            let id = tx.last_insert_rowid();
            super::pairs::insert(tx, id, &documents::body_text(sections))?;
            id
        }
    };
    // Leave the link intact on a no-op update. Deleting the last reference
    // also deletes the payload, including during a cascading document delete.
    tx.prepare_cached("DELETE FROM document_sections WHERE doc_id=?1 AND set_id<>?2")?
        .execute(params![doc_id, id])?;
    let ocr = sections
        .iter()
        .any(|(_, h, _, _)| h.starts_with("이미지 속 글자 · ") && h.ends_with('쪽'));
    tx.prepare_cached(
        "INSERT OR IGNORE INTO document_sections(doc_id,set_id,is_ocr) VALUES(?1,?2,?3)",
    )?
    .execute(params![doc_id, id, ocr])?;
    Ok(())
}

pub fn load(conn: &Connection, doc_id: i64) -> DbResult<Vec<Section>> {
    let (digest, payload): (Vec<u8>, Vec<u8>) = conn
        .prepare_cached(
            "SELECT s.digest, s.payload FROM section_sets s
         JOIN document_sections m ON m.set_id=s.id WHERE m.doc_id=?1",
        )?
        .query_row([doc_id], |r| Ok((r.get(0)?, r.get(1)?)))?;
    let mut data = Vec::new();
    ZlibDecoder::new(payload.as_slice()).read_to_end(&mut data)?;
    if blake3::hash(&data).as_bytes().as_slice() != digest {
        return Err(DbError::Invalid("section checksum mismatch".into()));
    }
    Ok(serde_json::from_slice(&data)?)
}

fn import_sections(tx: &Transaction<'_>) -> DbResult<()> {
    let mut ids = tx.prepare("SELECT id FROM documents ORDER BY id")?;
    let mut old = tx.prepare(
        "SELECT seq, heading_path, content, has_table FROM sections WHERE doc_id=?1 ORDER BY seq,id"
    )?;
    let mut migrated = 0i64;
    for row in ids.query_map([], |r| r.get::<_, i64>(0))? {
        let id = row?;
        let sections = old
            .query_map([id], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?
            .collect::<Result<Vec<Section>, _>>()?;
        store(tx, id, &sections)?;
        if load(tx, id)? != sections {
            return Err(DbError::Invalid(
                "section migration verification failed".into(),
            ));
        }
        migrated += sections.len() as i64;
        documents::index_sections(tx, id, sections)?;
    }
    if migrated != tx.query_row("SELECT count(*) FROM sections", [], |r| r.get::<_, i64>(0))? {
        return Err(DbError::Invalid(
            "orphaned sections in legacy database".into(),
        ));
    }
    Ok(())
}

// Check before changing even the journal mode. A newer index belongs to a
// different build. Recreating a missing v2 table would silently lose results.
pub fn needs_migration(conn: &Connection) -> DbResult<bool> {
    let version = conn.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0))?;
    if version == 0 {
        return Ok(true);
    }
    if version != SCHEMA_VERSION {
        return Err(DbError::Invalid(format!(
            "unsupported index version {version}"
        )));
    }
    let missing: Option<String> = conn
        .query_row(
            "WITH required(name) AS (VALUES
            ('documents'), ('memory_cards'), ('graph_nodes'), ('graph_edges'),
            ('app_meta'), ('ai_search_cache'), ('card_hash_cache'),
            ('section_sets'), ('document_sections'), ('release_sections'),
            ('docs_fts'), ('metadata_pairs'), ('body_pairs'), ('pair_vocab'), ('remove_pairs')
         )
         SELECT name FROM required EXCEPT SELECT name FROM sqlite_schema LIMIT 1",
            [],
            |r| r.get(0),
        )
        .optional()?;
    if let Some(name) = missing {
        return Err(DbError::Invalid(format!(
            "incomplete index: missing {name}"
        )));
    }
    Ok(false)
}

pub fn migrate(tx: &Transaction<'_>) -> DbResult<()> {
    let legacy: bool = tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_schema WHERE name='sections' AND type='table')",
        [],
        |r| r.get(0),
    )?;
    if !legacy
        && tx.query_row("SELECT EXISTS(SELECT 1 FROM documents)", [], |r| {
            r.get::<_, bool>(0)
        })?
    {
        return Err(DbError::Invalid("missing legacy sections".into()));
    }
    // All DDL, section conversion and search index replacement commit together.
    tx.execute_batch("DROP TABLE IF EXISTS docs_fts;")?;
    tx.execute_batch(SCHEMA)?;
    if legacy {
        import_sections(tx)?;
        tx.execute_batch(
            "
            INSERT INTO metadata_pairs(metadata_pairs) VALUES('optimize');
            INSERT INTO body_pairs(body_pairs) VALUES('optimize');
            INSERT INTO docs_fts(docs_fts) VALUES('optimize');
            INSERT INTO metadata_pairs(metadata_pairs) VALUES('integrity-check');
            INSERT INTO body_pairs(body_pairs) VALUES('integrity-check');
            INSERT INTO docs_fts(docs_fts) VALUES('integrity-check');
        ",
        )?;
        let missing: bool = tx.query_row(
            "SELECT EXISTS(SELECT id FROM documents WHERE parse_status='ok' EXCEPT SELECT rowid FROM docs_fts)",
            [], |r| r.get(0))?;
        if missing {
            return Err(DbError::Invalid("incomplete FTS migration".into()));
        }
        tx.execute_batch("DROP TABLE sections;")?;
    }
    tx.execute(
        "INSERT OR REPLACE INTO app_meta(key,value) VALUES('fts_writes','0')",
        [],
    )?;
    tx.pragma_update(None, "user_version", SCHEMA_VERSION)?;
    Ok(())
}

pub fn changed(tx: &Transaction<'_>, writes: usize) -> DbResult<()> {
    tx.execute(
        "UPDATE app_meta SET value=CAST(value AS INTEGER)+1 WHERE key='catalog_version'",
        [],
    )?;
    tx.execute(
        "UPDATE app_meta SET value=CAST(value AS INTEGER)+?1 WHERE key='fts_writes'",
        [writes as i64],
    )?;
    Ok(())
}

impl Database {
    // Called by the idle timer or manually. Never run VACUUM inside the
    // migration transaction. On low disk space a failed vacuum is retryable.
    pub fn maintain(&self, force: bool) -> DbResult<bool> {
        let writes = self.get_meta_i64("fts_writes", 0)?;
        let merge = force || writes >= 256;
        if merge {
            let tx = self.conn.unchecked_transaction()?;
            tx.execute_batch(
                "
                INSERT INTO metadata_pairs(metadata_pairs) VALUES('optimize');
                INSERT INTO body_pairs(body_pairs) VALUES('optimize');
                INSERT INTO docs_fts(docs_fts) VALUES('optimize');
                UPDATE app_meta SET value='0' WHERE key='fts_writes';
            ",
            )?;
            tx.commit()?;
        }
        let free: i64 = self
            .conn
            .query_row("PRAGMA freelist_count", [], |r| r.get(0))?;
        let pages: i64 = self.conn.query_row("PRAGMA page_count", [], |r| r.get(0))?;
        let size: i64 = self.conn.query_row("PRAGMA page_size", [], |r| r.get(0))?;
        let compact = force || (free * size >= 16 * 1024 * 1024 && free * 5 >= pages);
        if compact {
            self.conn.execute_batch("VACUUM;")?;
        }
        if merge || compact {
            self.conn
                .execute_batch("PRAGMA wal_checkpoint(TRUNCATE);")?;
        }
        Ok(merge || compact)
    }
}
