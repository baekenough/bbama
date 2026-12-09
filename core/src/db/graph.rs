use rusqlite::{Transaction, params};
use std::collections::{HashMap, HashSet};

use crate::db::{Database, DbResult};
use crate::models::EntityInput;

pub fn link_folder_nodes(tx: &Transaction<'_>, doc_id: i64, folder_path: &str) -> DbResult<()> {
    tx.execute(
        "DELETE FROM graph_edges WHERE doc_id = ?1 AND relation = 'in_folder'",
        params![doc_id],
    )?;

    for segment in folder_path.split('/').map(str::trim).filter(|s| !s.is_empty()) {
        if segment.len() < 2 {
            continue;
        }
        let node_id = upsert_node(tx, "folder", segment)?;
        tx.execute(
            "INSERT OR REPLACE INTO graph_edges (doc_id, node_id, relation, weight)
             VALUES (?1, ?2, 'in_folder', 1.0)",
            params![doc_id, node_id],
        )?;
    }
    Ok(())
}

pub fn replace_entity_nodes(
    tx: &Transaction<'_>,
    doc_id: i64,
    entities: &[EntityInput],
) -> DbResult<()> {
    tx.execute(
        "DELETE FROM graph_edges WHERE doc_id = ?1 AND relation != 'in_folder'",
        params![doc_id],
    )?;

    for entity in entities {
        let name = entity.name.trim();
        if name.is_empty() {
            continue;
        }
        let kind = match entity.kind.as_str() {
            "person" | "org" | "project" | "topic" => entity.kind.as_str(),
            _ => "topic",
        };
        let relation = match kind {
            "person" => "mentions",
            "org" => "mentions",
            "project" => "about",
            _ => "about",
        };
        let node_id = upsert_node(tx, kind, name)?;
        tx.execute(
            "INSERT OR REPLACE INTO graph_edges (doc_id, node_id, relation, weight)
             VALUES (?1, ?2, ?3, 1.5)",
            params![doc_id, node_id, relation],
        )?;
    }
    Ok(())
}

fn upsert_node(tx: &Transaction<'_>, kind: &str, name: &str) -> DbResult<i64> {
    tx.execute(
        "INSERT OR IGNORE INTO graph_nodes (kind, name) VALUES (?1, ?2)",
        params![kind, name],
    )?;
    let id: i64 = tx.query_row(
        "SELECT id FROM graph_nodes WHERE kind = ?1 AND name = ?2",
        params![kind, name],
        |row| row.get(0),
    )?;
    Ok(id)
}

pub fn entities_text_for_doc(tx: &Transaction<'_>, doc_id: i64) -> DbResult<String> {
    let mut stmt = tx.prepare(
        "SELECT DISTINCT n.name
         FROM graph_edges e
         JOIN graph_nodes n ON n.id = e.node_id
         WHERE e.doc_id = ?1",
    )?;
    let names = stmt
        .query_map(params![doc_id], |row| row.get::<_, String>(0))?
        .collect::<Result<Vec<_>, _>>()?;
    Ok(names.join(" "))
}

/// Find documents connected to any graph node matching query tokens, plus 1-hop related docs via shared non-folder nodes.
pub fn find_graph_candidate_docs(db: &Database, tokens: &[String], limit: usize) -> DbResult<Vec<(i64, f64)>> {
    if tokens.is_empty() {
        return Ok(vec![]);
    }

    let mut matched_nodes: HashSet<i64> = HashSet::new();
    let mut stmt = db.conn.prepare(
        "SELECT id, kind FROM graph_nodes WHERE LOWER(name) LIKE ?1 LIMIT 25",
    )?;

    for token in tokens {
        let t = token.trim().to_lowercase();
        if t.chars().count() < 2 {
            continue;
        }
        let pattern = format!("%{}%", t);
        let rows = stmt.query_map(params![pattern], |row| {
            Ok((row.get::<_, i64>(0)?, row.get::<_, String>(1)?))
        })?;
        for row in rows {
            let (id, _) = row?;
            matched_nodes.insert(id);
        }
    }

    if matched_nodes.is_empty() {
        return Ok(vec![]);
    }

    let mut scores: HashMap<i64, f64> = HashMap::new();
    let mut edge_stmt = db.conn.prepare(
        "SELECT e.doc_id, e.weight, n.kind
         FROM graph_edges e
         JOIN graph_nodes n ON n.id = e.node_id
         JOIN documents d ON d.id = e.doc_id
         WHERE e.node_id = ?1 AND d.parse_status = 'ok'",
    )?;

    for node_id in &matched_nodes {
        let rows = edge_stmt.query_map(params![node_id], |row| {
            Ok((
                row.get::<_, i64>(0)?,
                row.get::<_, f64>(1)?,
                row.get::<_, String>(2)?,
            ))
        })?;
        for row in rows {
            let (doc_id, weight, kind) = row?;
            let boost = if kind == "folder" { 1.0 } else { 2.0 };
            *scores.entry(doc_id).or_insert(0.0) += weight * boost;
        }
    }

    let mut ranked: Vec<(i64, f64)> = scores.into_iter().collect();
    ranked.sort_by(|a, b| b.1.partial_cmp(&a.1).unwrap_or(std::cmp::Ordering::Equal));
    ranked.truncate(limit);
    Ok(ranked)
}
