use super::{Database, storage};
use crate::models::{InstantItem, ParseFailureInput, ParsedDocInput, SectionInput};
use crate::search::instant::search_documents_hybrid;
use std::fs;

fn count(db: &Database, table: &str) -> usize {
    db.conn
        .query_row(&format!("SELECT COUNT(*) FROM {table}"), [], |r| r.get(0))
        .unwrap()
}

fn ids(db: &Database, q: &str) -> Vec<i64> {
    search_documents_hybrid(db, q, 20)
        .unwrap()
        .into_iter()
        .filter_map(|(_, it)| match it {
            InstantItem::Document { doc_id, .. } => Some(doc_id),
            _ => None,
        })
        .collect()
}

fn legacy() -> Database {
    let db = Database::open_in_memory().unwrap();
    db.conn.execute_batch("
        DROP VIEW ai_documents;
        DROP TABLE document_sections;
        DROP TABLE section_sets;
        DROP TABLE metadata_pairs;
        DROP TABLE pair_vocab;
        DROP TABLE body_pairs;
        DROP TABLE docs_fts;
        PRAGMA user_version=0;
        CREATE VIRTUAL TABLE docs_fts USING fts5(doc_id UNINDEXED,body_text,tokenize='trigram');
        CREATE TABLE sections(id INTEGER PRIMARY KEY,doc_id INTEGER,seq INTEGER,heading_path TEXT,content TEXT,has_table INTEGER);
        INSERT INTO documents(id,path,filename,folder_path,ext,file_size,mtime,content_hash,indexed_at)
        VALUES(42,'/x/a.pdf','a.pdf','x','pdf',12,4,'hash',1);
        INSERT INTO sections VALUES(1,42,1,'끝','원문',0),(2,42,0,'이미지 속 글자 · 1쪽','가나다'||char(0)||'계약서 예산',1);
        INSERT INTO docs_fts(rowid,doc_id,body_text) VALUES(999,42,'가나다');
    ").unwrap();
    db
}

#[test]
fn legacy_migration_is_lossless_and_keeps_ocr_local() {
    let db = legacy();
    for _ in 0..2 {
        db.configure_and_migrate().unwrap();
        assert_eq!(count(&db, "ai_documents"), 0);
        assert_eq!(count(&db, "section_sets"), 1);
        assert_eq!(ids(&db, "예산"), [42]);
        assert_eq!(ids(&db, "계약서"), [42]);
        let restored = storage::load(&db.conn, 42).unwrap();
        assert_eq!(
            restored[0],
            (
                0,
                "이미지 속 글자 · 1쪽".into(),
                "가나다\0계약서 예산".into(),
                true
            )
        );
        assert_eq!(restored[1].2, "원문");
        assert_eq!(
            count(
                &db,
                "sqlite_schema WHERE name IN ('sections','docs_fts_content')"
            ),
            0
        );
    }
}

#[test]
fn failed_upgrade_rolls_back_including_virtual_tables() {
    let db = legacy();
    db.conn
        .execute_batch(
            "DROP INDEX idx_documents_recent;
                        INSERT INTO sections VALUES(3,500,0,'','orphan',0);",
        )
        .unwrap();
    assert!(db.configure_and_migrate().is_err());
    assert_eq!(count(&db, "sections"), 3);
    assert_eq!(count(&db, "docs_fts WHERE rowid=999 AND doc_id=42"), 1);
    assert_eq!(count(&db, "sqlite_schema WHERE name='section_sets'"), 0);
    assert_eq!(
        count(&db, "sqlite_schema WHERE name='idx_documents_recent'"),
        0
    );
    db.conn
        .execute_batch("DELETE FROM sections WHERE doc_id=500")
        .unwrap();
    db.configure_and_migrate().unwrap();
    assert_eq!(ids(&db, "계약서"), [42]);
}

#[test]
fn future_schema_is_rejected_without_changing_the_file() {
    let root = std::env::temp_dir().join(format!("bbama-future-{}", std::process::id()));
    fs::create_dir_all(&root).unwrap();
    let path = root.join("index.db");
    {
        let db = rusqlite::Connection::open(&path).unwrap();
        db.execute_batch("CREATE TABLE future(id); PRAGMA user_version=77;")
            .unwrap();
    }
    let before = fs::read(&path).unwrap();
    assert!(matches!(
        Database::open(&path),
        Err(super::DbError::Invalid(_))
    ));
    assert_eq!(fs::read(&path).unwrap(), before);
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn missing_v2_objects_do_not_open_as_an_empty_index() {
    for (kind, name) in [
        ("TABLE", "metadata_pairs"),
        ("TABLE", "docs_fts"),
        ("TABLE", "section_sets"),
        ("TRIGGER", "remove_pairs"),
    ] {
        let db = Database::open_in_memory().unwrap();
        db.conn
            .execute_batch(&format!("DROP {kind} {name}"))
            .unwrap();
        assert!(matches!(
            db.configure_and_migrate(),
            Err(super::DbError::Invalid(_))
        ));
        assert_eq!(count(&db, &format!("sqlite_schema WHERE name='{name}'")), 0);
    }
}

#[test]
fn out_of_space_rolls_back_and_the_same_index_can_be_retried() {
    let db = legacy();
    // Force the conversion to grow beyond the pages freed by the old FTS.
    db.conn
        .execute(
            "UPDATE sections SET content=?1 WHERE id=1",
            ["봄여름가을겨울".repeat(5000)],
        )
        .unwrap();
    let pages: i64 = db
        .conn
        .query_row("PRAGMA page_count", [], |r| r.get(0))
        .unwrap();
    db.conn
        .pragma_update(None, "max_page_count", pages)
        .unwrap();
    match db.configure_and_migrate() {
        Err(super::DbError::Sqlite(e)) => {
            assert_eq!(e.sqlite_error_code(), Some(rusqlite::ErrorCode::DiskFull))
        }
        _ => panic!("expected SQLITE_FULL"),
    }
    assert_eq!(count(&db, "sections"), 2);
    assert_eq!(count(&db, "docs_fts WHERE rowid=999 AND doc_id=42"), 1);
    db.conn
        .pragma_update(None, "max_page_count", 10000)
        .unwrap();
    db.configure_and_migrate().unwrap();
    assert_eq!(ids(&db, "봄여름"), [42]);
}

#[test]
fn corrupt_section_payload_is_never_returned_as_text() {
    let db = legacy();
    db.configure_and_migrate().unwrap();
    db.conn
        .execute("UPDATE section_sets SET digest=zeroblob(32)", [])
        .unwrap();
    assert!(matches!(
        db.get_document_text(42, 1000),
        Err(super::DbError::Invalid(_))
    ));
    db.conn
        .execute("UPDATE section_sets SET payload=zeroblob(16)", [])
        .unwrap();
    assert!(db.get_document_text(42, 1000).is_err());
}

#[test]
fn pair_index_matches_legacy_like_and_non_overlapping_count() {
    let mut db = Database::open_in_memory().unwrap();
    let tx = db.conn.transaction().unwrap();
    let text = "가가가가가 AAaAa aA 예산 A_B 50%";
    super::pairs::insert(&tx, 1, text).unwrap();
    for token in ["가가", "예산", "AA", "Aa", "aA", "aa", "a_", "0%", "없음"] {
        let expected: Option<i64> = tx
            .query_row(
                "SELECT CASE WHEN ?1 LIKE ?2 ESCAPE '\\' THEN
                   (length(?1)-length(replace(?1, ?3, ''))) / length(?3) END",
                rusqlite::params![
                    text,
                    format!("%{}%", token.replace('%', "\\%").replace('_', "\\_")),
                    token
                ],
                |r| r.get(0),
            )
            .unwrap();
        let (lo, hi, case) = super::pairs::bounds(token);
        let actual: Option<i64> = tx
            .query_row(
                "SELECT MAX(CASE WHEN substr(term,12,1)=?3 THEN CAST(substr(term,13) AS INTEGER)
                                 ELSE 0 END)
                 FROM pair_vocab WHERE term>=?1 AND term<?2 AND doc=1",
                rusqlite::params![lo, hi, case],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(actual, expected, "{token}");
    }
}

#[test]
fn shared_sections_edits_deletes_cache_reset_and_maintenance() {
    let root = std::env::temp_dir().join(format!("bbama-packs-{}", std::process::id()));
    fs::create_dir_all(&root).unwrap();
    let fixture = |name: &str, text: &str| {
        let p = root.join(name);
        fs::write(&p, text).unwrap();
        ParsedDocInput {
            path: p.to_string_lossy().into(),
            home_path: root.to_string_lossy().into(),
            title: None,
            toc: vec![],
            preview: text.into(),
            has_tables: false,
            sections: vec![SectionInput {
                heading_path: "".into(),
                content: text.into(),
                has_table: false,
            }],
        }
    };
    let mut db = Database::open_in_memory().unwrap();
    let a = fixture("견적서.txt", "예산 분석용 AABB AABB");
    let b = fixture("지출.txt", "예산 분석용 AABB AABB");
    let id = db.upsert_parsed_document(&a).unwrap().doc_id;
    let other = db.upsert_parsed_document(&b).unwrap().doc_id;
    db.upsert_parsed_document(&a).unwrap();
    assert_eq!(count(&db, "section_sets"), 1);
    assert_eq!(ids(&db, "ㄱㅈㅅ"), [id]);
    assert_eq!(ids(&db, "예산").len(), 2);
    assert_eq!(ids(&db, "aa").len(), 2);
    assert_eq!(ids(&db, "지출"), [other]);
    let edit = fixture("견적서.txt", "외부인력 사과");
    db.upsert_parsed_document(&edit).unwrap();
    assert_eq!(count(&db, "section_sets"), 2);
    assert_eq!(ids(&db, "분석용"), [other]);
    assert_eq!(ids(&db, "예산"), [other]);
    assert_eq!(ids(&db, "사과"), [id]);
    db.delete_document(&a.path).unwrap();
    assert_eq!(count(&db, "section_sets"), 1);
    assert!(ids(&db, "ㄱㅈㅅ").is_empty());
    assert!(ids(&db, "사과").is_empty());
    assert!(!db.maintain(false).unwrap());
    let version = db.catalog_version().unwrap();
    db.bump_meta_i64("fts_writes", 256).unwrap();
    assert!(db.maintain(false).unwrap());
    assert!(db.maintain(true).unwrap());
    assert_eq!(version, db.catalog_version().unwrap());
    assert_eq!(ids(&db, "예산"), [other]);
    db.mark_parse_failed(&ParseFailureInput {
        path: b.path.clone(),
        home_path: b.home_path.clone(),
        error: "test".into(),
    })
    .unwrap();
    assert!(ids(&db, "예산").is_empty());
    assert_eq!(count(&db, "section_sets"), 0);
    db.upsert_parsed_document(&b).unwrap();
    db.reset_index().unwrap();
    for table in [
        "section_sets",
        "document_sections",
        "docs_fts",
        "body_pairs",
        "metadata_pairs",
        "pair_vocab",
    ] {
        assert_eq!(count(&db, table), 0, "{table}");
    }
    fs::remove_dir_all(root).unwrap();
}
