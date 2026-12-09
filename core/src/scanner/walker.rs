use std::collections::{HashMap, HashSet};
use std::fs::File;
use std::io::Read;
use std::path::Path;
use walkdir::WalkDir;

use crate::db::{Database, DbResult};
use crate::models::{ScanConfig, ScanDiffResult};
use crate::scanner::filter::{FileParserKind, PathFilter};

pub fn hash_file_blake3(path: &Path) -> std::io::Result<String> {
    let mut file = File::open(path)?;
    let mut hasher = blake3::Hasher::new();
    let mut buf = [0u8; 64 * 1024];
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hasher.finalize().to_hex().to_string())
}

pub fn load_existing_metadata(db: &Database) -> DbResult<HashMap<String, (i64, f64, String, String)>> {
    let mut existing: HashMap<String, (i64, f64, String, String)> = HashMap::new();
    let mut stmt = db.conn.prepare(
        "SELECT path, file_size, mtime, content_hash, parse_status FROM documents",
    )?;
    let rows = stmt.query_map([], |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, i64>(1)?,
            row.get::<_, f64>(2)?,
            row.get::<_, String>(3)?,
            row.get::<_, String>(4)?,
        ))
    })?;
    for row in rows {
        let (p, sz, mt, hash, status) = row?;
        existing.insert(p, (sz, mt, hash, status));
    }
    Ok(existing)
}

pub fn scan_diff(
    db: &Database,
    root_path: &Path,
    config: &ScanConfig,
) -> DbResult<ScanDiffResult> {
    let existing = load_existing_metadata(db)?;
    Ok(scan_diff_lockfree(&existing, root_path, config))
}

/// Lock-free filesystem walk + BLAKE3 hashing so instant searches are never blocked during scans.
pub fn scan_diff_lockfree(
    existing: &HashMap<String, (i64, f64, String, String)>,
    root_path: &Path,
    config: &ScanConfig,
) -> ScanDiffResult {
    let filter = PathFilter::from_config(config);

    let mut seen: HashSet<String> = HashSet::new();
    let mut native_files: Vec<(f64, String)> = Vec::new();
    let mut kordoc_files: Vec<(f64, String)> = Vec::new();
    let mut unchanged_count = 0usize;
    let mut scanned_total = 0usize;

    let root_str = root_path.to_string_lossy().to_string();

    let walker = WalkDir::new(root_path)
        .follow_links(false)
        .into_iter()
        .filter_entry(|entry| {
            let is_root = entry.depth() == 0;
            if entry.file_type().is_dir() {
                filter.should_descend_dir(entry.path(), is_root)
            } else {
                true
            }
        });

    for entry in walker.flatten() {
        if !entry.file_type().is_file() {
            continue;
        }
        let path = entry.path();
        let Some(kind) = filter.classify_file(path) else {
            continue;
        };
        let Ok(meta) = entry.metadata() else {
            continue;
        };
        let file_size = meta.len();
        if file_size == 0 || file_size > filter.max_file_size_bytes {
            continue;
        }

        scanned_total += 1;
        let path_str = path.to_string_lossy().to_string();
        seen.insert(path_str.clone());

        let mtime = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|d| d.as_secs_f64())
            .unwrap_or(0.0);

        if let Some((old_size, old_mtime, old_hash, old_status)) = existing.get(&path_str) {
            let same_meta =
                *old_size == file_size as i64 && (*old_mtime - mtime).abs() < 0.01;
            if same_meta && old_status == "ok" {
                unchanged_count += 1;
                continue;
            }
            if same_meta && old_status == "failed" {
                // Skip repeatedly failing unchanged files until user modifies or resets
                unchanged_count += 1;
                continue;
            }
            // mtime/size changed: verify BLAKE3 hash before re-parsing
            if old_status == "ok" && !old_hash.is_empty() {
                if let Ok(new_hash) = hash_file_blake3(path) {
                    if &new_hash == old_hash {
                        unchanged_count += 1;
                        continue;
                    }
                }
            }
        }

        match kind {
            FileParserKind::Native => native_files.push((mtime, path_str)),
            FileParserKind::Kordoc => kordoc_files.push((mtime, path_str)),
        }
    }

    // Prioritize most recently modified files first so fresh work documents get indexed immediately!
    kordoc_files.sort_by(|a, b| b.0.partial_cmp(&a.0).unwrap_or(std::cmp::Ordering::Equal));
    native_files.sort_by(|a, b| b.0.partial_cmp(&a.0).unwrap_or(std::cmp::Ordering::Equal));

    // Deleted paths under root_path
    let prefix_slash = format!("{}/", root_str.trim_end_matches('/'));
    let deleted_paths: Vec<String> = existing
        .keys()
        .filter(|p| p.starts_with(&prefix_slash) && !seen.contains(*p))
        .cloned()
        .collect();

    ScanDiffResult {
        native_files: native_files.into_iter().map(|(_, p)| p).collect(),
        kordoc_files: kordoc_files.into_iter().map(|(_, p)| p).collect(),
        deleted_paths,
        unchanged_count,
        scanned_total,
    }
}
