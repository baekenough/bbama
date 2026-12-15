//! Trigram MATCH cannot find two characters. Index each distinct overlapping
//! pair once per shared body, with its non-overlapping frequency (as in SQL
//! replace). The vocabulary range gives both the set IDs and exact frequencies
//! without retaining or decompressing every body on each keystroke.
use rusqlite::{Transaction, params};
use std::collections::HashMap;
use std::fmt::Write;

use super::DbResult;

fn key(a: char, b: char) -> u64 {
    // 2 Unicode scalars fit in 42 bits. SQLite LIKE folds ASCII only.
    ((a.to_ascii_lowercase() as u64) << 21) | b.to_ascii_lowercase() as u64
}

fn case_bits(a: char, b: char) -> u8 {
    (a.is_ascii_uppercase() as u8) * 2 + b.is_ascii_uppercase() as u8
}

pub fn bounds(token: &str) -> (String, String, String) {
    let mut chars = token.chars();
    let (a, b) = (chars.next().unwrap(), chars.next().unwrap());
    let low = format!("{:011x}", key(a, b));
    (low.clone(), format!("{low}z"), case_bits(a, b).to_string())
}

pub fn insert(tx: &Transaction<'_>, set_id: i64, text: &str) -> DbResult<()> {
    let mut counts = HashMap::new();
    for (i, pair) in text.chars().zip(text.chars().skip(1)).enumerate() {
        let (count, next) = counts.entry(pair).or_insert((0, 0));
        if i >= *next {
            *count += 1;
            *next = i + 2;
        }
    }
    // Fixed width 11 hex digits, one case digit, then a decimal frequency.
    let mut terms = String::with_capacity(counts.len() * 15);
    for ((a, b), (n, _)) in counts {
        write!(&mut terms, "{:011x}{}{n} ", key(a, b), case_bits(a, b)).unwrap();
    }
    tx.prepare_cached("INSERT INTO body_pairs(rowid,terms) VALUES(?1,?2)")?
        .execute(params![set_id, terms])?;
    Ok(())
}

// For filenames and summaries only membership is needed; SQLite LIKE checks
// each candidate again. No new pairs may span two different metadata fields.
pub fn metadata(tx: &Transaction<'_>, doc_id: i64, fields: &[&str]) -> DbResult<()> {
    let mut terms = String::new();
    for field in fields {
        for (a, b) in field.chars().zip(field.chars().skip(1)) {
            write!(&mut terms, "{:011x} ", key(a, b)).unwrap();
        }
    }
    tx.prepare_cached("INSERT OR REPLACE INTO metadata_pairs(rowid,terms) VALUES(?1,?2)")?
        .execute(params![doc_id, terms])?;
    Ok(())
}
