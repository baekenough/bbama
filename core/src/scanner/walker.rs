use std::collections::{HashMap, HashSet};
use std::fs::{File, Metadata};
use std::io::Read;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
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

/// macOS `SF_DATALESS` (sys/stat.h): the file is a cloud placeholder (OneDrive / iCloud
/// "online-only") whose content is not on disk. Opening and reading it makes the File Provider
/// download it, so such files must only ever be stat'ed.
pub const SF_DATALESS: u32 = 0x4000_0000;

/// Prefix of the `content_hash` stored for placeholder documents (never a real BLAKE3 hex digest).
pub const DATALESS_HASH_PREFIX: &str = "dataless:";

pub fn is_dataless_flags(st_flags: u32) -> bool {
    st_flags & SF_DATALESS != 0
}

/// Metadata-only check; `stat`/`lstat` never trigger a download.
#[cfg(target_os = "macos")]
pub fn is_dataless_metadata(meta: &Metadata) -> bool {
    use std::os::macos::fs::MetadataExt;
    is_dataless_flags(meta.st_flags())
}

#[cfg(not(target_os = "macos"))]
pub fn is_dataless_metadata(_meta: &Metadata) -> bool {
    false
}

pub fn is_dataless_path(path: &Path) -> bool {
    std::fs::metadata(path)
        .map(|m| is_dataless_metadata(&m))
        .unwrap_or(false)
}

/// Content-free fingerprint for a placeholder: size + mtime + path, so two different
/// online-only files with equal size/mtime never share a hash (and a memory card).
pub fn placeholder_fingerprint(path: &Path, size: u64, mtime: f64) -> String {
    let path_hash = blake3::hash(path.to_string_lossy().as_bytes()).to_hex();
    format!("{}{}:{:.3}:{}", DATALESS_HASH_PREFIX, size, mtime, &path_hash[..16])
}

/// Expands a leading `~` and drops empty entries.
pub(super) fn expand_root(raw: &str) -> Option<PathBuf> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    if trimmed == "~" || trimmed.starts_with("~/") {
        let home = std::env::var("HOME").ok()?;
        return Some(PathBuf::from(format!("{}{}", home, &trimmed[1..])));
    }
    Some(PathBuf::from(trimmed))
}

fn path_has_prefix(path: &str, prefix: &str) -> bool {
    let prefix = prefix.trim_end_matches('/');
    !prefix.is_empty() && (path == prefix || path.starts_with(&format!("{}/", prefix)))
}

/// Lock-free filesystem walk + BLAKE3 hashing so instant searches are never blocked during scans.
pub fn scan_diff_lockfree(
    existing: &HashMap<String, (i64, f64, String, String)>,
    root_path: &Path,
    config: &ScanConfig,
) -> ScanDiffResult {
    scan_diff_with(existing, root_path, config, &|_, meta| is_dataless_metadata(meta))
}

/// Walks `root_path` plus every `config.extra_included_dirs` root.
/// `is_dataless` is injectable for tests; production passes the SF_DATALESS check.
pub fn scan_diff_with(
    existing: &HashMap<String, (i64, f64, String, String)>,
    root_path: &Path,
    config: &ScanConfig,
    is_dataless: &dyn Fn(&Path, &Metadata) -> bool,
) -> ScanDiffResult {
    let filter = PathFilter::from_config(config);

    let mut seen: HashSet<String> = HashSet::new();
    let mut native_files: Vec<(f64, String)> = Vec::new();
    let mut kordoc_files: Vec<(f64, String)> = Vec::new();
    let mut placeholder_files: Vec<(f64, String)> = Vec::new();
    let mut unchanged_count = 0usize;
    let mut scanned_total = 0usize;

    // Primary root first, then the extra roots. Paths keep the root as given (e.g. ~/OneDrive/...)
    // so folder names stay readable; the symlinked root itself is followed.
    let included_roots: Vec<PathBuf> = config
        .extra_included_dirs
        .iter()
        .filter_map(|r| expand_root(r))
        .collect();
    let mut roots: Vec<PathBuf> = vec![root_path.to_path_buf()];
    roots.extend(included_roots.iter().cloned());

    // Directories already walked, by (device, inode): a folder reachable from two roots
    // (a root inside home, a symlink and its target, the same root listed twice) is walked once.
    let mut visited_dirs: HashSet<(u64, u64)> = HashSet::new();
    let mut walked_roots: Vec<String> = Vec::new();

    let mut unavailable = Vec::<PathBuf>::new();
    for root in &roots {
        let root_str = root.to_string_lossy().trim_end_matches('/').to_string();
        if filter.explicitly_excluded(root) {
            walked_roots.push(root_str);
            continue;
        }
        // Only the root may be a link. Resolve it once and compare descendants
        // against both names without opening any cloud placeholder.
        let Some(physical) = root.canonicalize().ok().filter(|p| p.is_dir()) else {
            unavailable.push(root.clone());
            continue;
        };
        if filter.explicitly_excluded(&physical) {
            walked_roots.push(root_str);
            continue;
        }

        let walker = WalkDir::new(root)
            .follow_links(false)
            .follow_root_links(true)
            .into_iter()
            .filter_entry(|entry| {
                if !entry.file_type().is_dir() {
                    return true;
                }
                if !filter.should_descend_dir(entry.path(), entry.depth() == 0) {
                    return false;
                }
                if physical != *root {
                    let Ok(relative) = entry.path().strip_prefix(root) else { return false };
                    if filter.explicitly_excluded(&physical.join(relative)) {
                        return false;
                    }
                }
                match entry.metadata() {
                    Ok(meta) => visited_dirs.insert((meta.dev(), meta.ino())),
                    Err(_) => false,
                }
            });

        let mut root_walked = false;
        for result in walker {
            let entry = match result {
                Ok(entry) => entry,
                Err(error) => {
                    unavailable.push(error.path().unwrap_or(root).to_path_buf());
                    continue;
                }
            };
            if entry.depth() == 0 {
                root_walked = true;
            }
            if !entry.file_type().is_file() {
                continue;
            }
            let path = entry.path();
            let Some(kind) = filter.classify_file(path) else {
                continue;
            };
            let Ok(meta) = entry.metadata() else {
                unavailable.push(path.to_path_buf());
                continue;
            };
            let file_size = meta.len();
            if file_size == 0 || file_size > filter.max_file_size_bytes {
                continue;
            }

            let path_str = path.to_string_lossy().to_string();
            if !seen.insert(path_str.clone()) {
                continue;
            }
            scanned_total += 1;
            let dataless = is_dataless(path, &meta);

            let mtime = meta
                .modified()
                .ok()
                .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                .map(|d| d.as_secs_f64())
                .unwrap_or(0.0);

            if let Some((old_size, old_mtime, old_hash, old_status)) = existing.get(&path_str) {
                let same_meta =
                    *old_size == file_size as i64 && (*old_mtime - mtime).abs() < 0.01;
                let was_placeholder = old_hash.starts_with(DATALESS_HASH_PREFIX);
                // A placeholder that has since been downloaded keeps its size/mtime, so it would
                // look unchanged: re-parse it to pick up the real content.
                let materialized = was_placeholder && !dataless;
                if same_meta && old_status == "ok" && !materialized {
                    unchanged_count += 1;
                    continue;
                }
                if same_meta && old_status == "failed" {
                    // Skip repeatedly failing unchanged files until user modifies or resets
                    unchanged_count += 1;
                    continue;
                }
                // mtime/size changed: verify BLAKE3 hash before re-parsing.
                // Never hash a dataless file (reading it would download it).
                if old_status == "ok" && !old_hash.is_empty() && !was_placeholder && !dataless {
                    if let Ok(new_hash) = hash_file_blake3(path) {
                        if &new_hash == old_hash {
                            unchanged_count += 1;
                            continue;
                        }
                    }
                }
            }

            if dataless {
                placeholder_files.push((mtime, path_str));
                continue;
            }
            match kind {
                FileParserKind::Native => native_files.push((mtime, path_str)),
                FileParserKind::Kordoc => kordoc_files.push((mtime, path_str)),
            }
        }
        if root_walked {
            walked_roots.push(root_str);
        }
    }

    // Prioritize most recently modified files first so fresh work documents get indexed immediately!
    let by_mtime_desc = |a: &(f64, String), b: &(f64, String)| {
        b.0.partial_cmp(&a.0).unwrap_or(std::cmp::Ordering::Equal)
    };
    kordoc_files.sort_by(by_mtime_desc);
    native_files.sort_by(by_mtime_desc);
    placeholder_files.sort_by(by_mtime_desc);

    // Deleted: under a walked root but not seen (gone, or now excluded), or orphaned from an
    // extra root the user removed (outside the primary root and outside every configured root).
    // Documents under a configured root that could not be walked (unmounted disk) are kept.
    let primary_str = root_path.to_string_lossy().trim_end_matches('/').to_string();
    let configured: Vec<String> = included_roots
        .iter()
        .map(|r| r.to_string_lossy().trim_end_matches('/').to_string())
        .collect();
    let deleted_paths: Vec<String> = existing
        .keys()
        .filter(|p| !seen.contains(*p))
        .filter(|p| {
            let path = Path::new(p);
            if filter.explicitly_excluded(path) {
                return true;
            }
            if unavailable.iter().any(|root| path.starts_with(root)) {
                return false;
            }
            let under_walked = walked_roots.iter().any(|r| path_has_prefix(p, r));
            let orphaned = !path_has_prefix(p, &primary_str)
                && !configured.iter().any(|r| path_has_prefix(p, r));
            under_walked || orphaned
        })
        .cloned()
        .collect();

    ScanDiffResult {
        native_files: native_files.into_iter().map(|(_, p)| p).collect(),
        kordoc_files: kordoc_files.into_iter().map(|(_, p)| p).collect(),
        deleted_paths,
        placeholder_files: placeholder_files.into_iter().map(|(_, p)| p).collect(),
        unchanged_count,
        scanned_total,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    fn tmp_root(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "bbama-walker-{}-{}-{}",
            name,
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn write(path: &Path, text: &str) {
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, text).unwrap();
    }

    fn all_new(diff: &ScanDiffResult) -> Vec<String> {
        let mut v: Vec<String> = diff
            .native_files
            .iter()
            .chain(diff.kordoc_files.iter())
            .chain(diff.placeholder_files.iter())
            .cloned()
            .collect();
        v.sort();
        v
    }

    fn not_dataless(_: &Path, _: &Metadata) -> bool {
        false
    }

    #[test]
    fn dataless_flag_bit() {
        assert!(is_dataless_flags(0x4000_0000));
        assert!(is_dataless_flags(0x4000_0020));
        assert!(!is_dataless_flags(0x20)); // SF_ARCHIVED etc.
        assert!(!is_dataless_flags(0));
    }

    #[test]
    fn disabled_default_exclude_is_scanned() {
        let home = tmp_root("disabled");
        write(&home.join("work/logs/a.md"), "# a");
        write(&home.join("work/temp/b.md"), "# b");
        let existing = HashMap::new();

        let default_cfg = ScanConfig::default();
        let diff = scan_diff_with(&existing, &home, &default_cfg, &not_dataless);
        assert!(all_new(&diff).is_empty(), "logs/temp excluded by default");

        let cfg = ScanConfig {
            disabled_default_excludes: vec!["logs".to_string()],
            ..ScanConfig::default()
        };
        let diff = scan_diff_with(&existing, &home, &cfg, &not_dataless);
        let files = all_new(&diff);
        assert_eq!(files.len(), 1);
        assert!(files[0].ends_with("work/logs/a.md"));
        fs::remove_dir_all(&home).ok();
    }

    #[test]
    fn included_root_under_excluded_name_and_symlink_dedupe() {
        let base = tmp_root("include");
        let home = base.join("home");
        // Mirrors ~/OneDrive -> ~/Library/CloudStorage/OneDrive-x
        let cloud = home.join("Library/CloudStorage/OneDrive-x");
        write(&cloud.join("01.sales/report.md"), "# report");
        write(&cloud.join("Library/inner.md"), "# still excluded by name inside the root");
        write(&home.join("notes/n.md"), "# note");
        std::os::unix::fs::symlink(&cloud, home.join("OneDrive")).unwrap();
        let existing = HashMap::new();

        // Without the include, the cloud folder is unreachable (Library excluded, symlink not followed).
        let diff = scan_diff_with(&existing, &home, &ScanConfig::default(), &not_dataless);
        assert_eq!(all_new(&diff).len(), 1);

        let link = home.join("OneDrive").to_string_lossy().to_string();
        let target = cloud.to_string_lossy().to_string();
        let cfg = ScanConfig {
            // Same folder listed via the symlink, via its target and twice: walked once.
            extra_included_dirs: vec![link.clone(), target.clone(), format!("{}/", link)],
            ..ScanConfig::default()
        };
        let diff = scan_diff_with(&existing, &home, &cfg, &not_dataless);
        let files = all_new(&diff);
        assert_eq!(files.len(), 2, "{:?}", files);
        assert!(files.iter().any(|f| f == &format!("{}/01.sales/report.md", link)),
            "paths keep the root as given: {:?}", files);
        assert!(!files.iter().any(|f| f.contains("inner.md")));
        assert_eq!(diff.scanned_total, 2);
        fs::remove_dir_all(&base).ok();
    }

    #[test]
    fn alias_exclusions_and_temporarily_unmounted_home_subroot() {
        let home = tmp_root("cloud-alias");
        let target = home.join("Library/CloudStorage/drive");
        let link = home.join("OneDrive");
        write(&target.join("secret/a.md"), "test");
        std::os::unix::fs::symlink(&target, &link).unwrap();
        let file = link.join("secret/a.md").to_string_lossy().into_owned();
        let mut cfg = ScanConfig {
            extra_included_dirs: vec![link.to_string_lossy().into_owned()],
            ..ScanConfig::default()
        };
        let existing = HashMap::from([(file.clone(), (4, 0.0, "old".into(), "ok".into()))]);
        for excluded in [&target, &target.join("secret"), &link] {
            cfg.extra_excluded_dirs = vec![excluded.to_string_lossy().into_owned()];
            let diff = scan_diff_with(&existing, &home, &cfg, &not_dataless);
            assert_eq!(diff.scanned_total, 0);
            assert_eq!(diff.deleted_paths, [file.clone()]);
        }
        cfg.extra_excluded_dirs.clear();
        fs::rename(&target, home.join("Library/offline")).unwrap();
        let diff = scan_diff_with(&existing, &home, &cfg, &not_dataless);
        assert!(diff.deleted_paths.is_empty());
        cfg.extra_included_dirs.clear();
        let diff = scan_diff_with(&existing, &home, &cfg, &not_dataless);
        assert_eq!(diff.deleted_paths, [file]);
        fs::remove_dir_all(home).unwrap();
    }

    #[test]
    fn included_root_inside_home_is_not_indexed_twice() {
        let home = tmp_root("inside");
        write(&home.join("Documents/work/a.md"), "# a");
        let cfg = ScanConfig {
            extra_included_dirs: vec![home.join("Documents/work").to_string_lossy().to_string()],
            ..ScanConfig::default()
        };
        let diff = scan_diff_with(&HashMap::new(), &home, &cfg, &not_dataless);
        assert_eq!(all_new(&diff).len(), 1);
        fs::remove_dir_all(&home).ok();
    }

    #[test]
    fn dataless_files_become_placeholders_and_are_never_hashed() {
        let home = tmp_root("dataless");
        let online = home.join("cloud/online-only.md");
        let local = home.join("cloud/local.md");
        write(&online, "# remote");
        write(&local, "# local");
        let marks_online = |p: &Path, _: &Metadata| p.ends_with("online-only.md");

        let diff = scan_diff_with(&HashMap::new(), &home, &ScanConfig::default(), &marks_online);
        assert_eq!(diff.placeholder_files, vec![online.to_string_lossy().to_string()]);
        assert_eq!(diff.native_files, vec![local.to_string_lossy().to_string()]);

        // Indexed earlier as a placeholder, still online-only, metadata changed:
        // must stay a placeholder and must not be hashed (hashing = reading = download).
        let meta = fs::metadata(&online).unwrap();
        let mut existing = HashMap::new();
        existing.insert(
            online.to_string_lossy().to_string(),
            (meta.len() as i64 + 1, 0.0, "dataless:x".to_string(), "ok".to_string()),
        );
        let diff = scan_diff_with(&existing, &home, &ScanConfig::default(), &marks_online);
        assert_eq!(diff.placeholder_files.len(), 1);

        // Same metadata, still online-only -> unchanged.
        let mtime = meta.modified().unwrap().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs_f64();
        existing.insert(
            online.to_string_lossy().to_string(),
            (meta.len() as i64, mtime, "dataless:x".to_string(), "ok".to_string()),
        );
        let diff = scan_diff_with(&existing, &home, &ScanConfig::default(), &marks_online);
        assert!(diff.placeholder_files.is_empty());
        assert_eq!(diff.unchanged_count, 1);

        // Downloaded since (no longer dataless, same size/mtime) -> re-parsed for real content.
        let diff = scan_diff_with(&existing, &home, &ScanConfig::default(), &not_dataless);
        assert!(diff.native_files.iter().any(|p| p.ends_with("online-only.md")));
        fs::remove_dir_all(&home).ok();
    }

    #[test]
    fn html_files_are_native_and_unchanged_after_upsert() {
        let home = tmp_root("html-native");
        let page = home.join("site/Index.HTML");
        let legacy = home.join("site/old.htm");
        write(&page, "<html><body><p>hello world</p></body></html>");
        write(&legacy, "<html><body>legacy</body></html>");
        write(&home.join("notes/n.md"), "# note");
        let mut db = Database::open_in_memory().unwrap();

        let diff = scan_diff(&db, &home, &ScanConfig::default()).unwrap();
        let mut native = diff.native_files.clone();
        native.sort();
        let mut want = vec![
            legacy.to_string_lossy().to_string(),
            page.to_string_lossy().to_string(),
            home.join("notes/n.md").to_string_lossy().to_string(),
        ];
        want.sort();
        assert_eq!(native, want);
        assert!(diff.kordoc_files.is_empty());
        assert!(diff.placeholder_files.is_empty());

        // Parse and upsert natively (what Swift does), then rescan: nothing is re-queued.
        for p in &diff.native_files {
            let parsed = crate::parser::markdown::parse_native_file(Path::new(p), &home).unwrap();
            db.upsert_parsed_document(&parsed).unwrap();
        }
        let diff = scan_diff(&db, &home, &ScanConfig::default()).unwrap();
        assert!(diff.native_files.is_empty());
        assert_eq!(diff.unchanged_count, 3);

        // Not allowed -> not indexed at all.
        let cfg = ScanConfig {
            allowed_extensions: vec!["md".to_string()],
            ..ScanConfig::default()
        };
        let diff = scan_diff_with(&HashMap::new(), &home, &cfg, &not_dataless);
        assert_eq!(diff.native_files.len(), 1);

        // Online-only html is a placeholder, never read.
        let marks_page = |p: &Path, _: &Metadata| p.ends_with("Index.HTML");
        let diff = scan_diff_with(&HashMap::new(), &home, &ScanConfig::default(), &marks_page);
        assert_eq!(diff.placeholder_files, vec![page.to_string_lossy().to_string()]);
        assert!(!diff.native_files.contains(&page.to_string_lossy().to_string()));
        fs::remove_dir_all(&home).ok();
    }

    #[test]
    fn deleted_paths_cover_removed_roots_but_keep_unmounted_ones() {
        let base = tmp_root("deleted");
        let home = base.join("home");
        let extra = base.join("extra");
        write(&home.join("a.md"), "# a");
        write(&extra.join("b.md"), "# b");
        let a = home.join("a.md").to_string_lossy().to_string();
        let b = extra.join("b.md").to_string_lossy().to_string();
        let gone = home.join("gone.md").to_string_lossy().to_string();
        let unmounted = base.join("nas/c.md").to_string_lossy().to_string();
        let mut existing = HashMap::new();
        for p in [&a, &b, &gone, &unmounted] {
            existing.insert(p.clone(), (1i64, 0.0, String::new(), "ok".to_string()));
        }

        // extra removed from settings, NAS still configured but unmounted
        let cfg = ScanConfig {
            extra_included_dirs: vec![base.join("nas").to_string_lossy().to_string()],
            ..ScanConfig::default()
        };
        let diff = scan_diff_with(&existing, &home, &cfg, &not_dataless);
        let mut deleted = diff.deleted_paths.clone();
        deleted.sort();
        let mut want = vec![b.clone(), gone.clone()];
        want.sort();
        assert_eq!(deleted, want);
        fs::remove_dir_all(&base).ok();
    }

    #[test]
    fn placeholder_fingerprint_is_not_a_blake3_digest_and_differs_per_path() {
        let a = placeholder_fingerprint(Path::new("/x/a.pdf"), 10, 1.0);
        let b = placeholder_fingerprint(Path::new("/x/b.pdf"), 10, 1.0);
        assert!(a.starts_with(DATALESS_HASH_PREFIX));
        assert_ne!(a, b);
    }

    #[test]
    fn old_scan_config_json_still_parses() {
        let cfg: ScanConfig = serde_json::from_str(
            r#"{"extra_excluded_dirs":["/x"],"allowed_extensions":["md"],"max_file_size_bytes":10}"#,
        )
        .unwrap();
        assert!(cfg.extra_included_dirs.is_empty());
        assert!(cfg.disabled_default_excludes.is_empty());
    }
}

/// READ-ONLY check against a real cloud folder on this Mac (stat only, never reads content).
/// Run with: BBAMA_REAL_CLOUD_ROOT=~/OneDrive cargo test -- --ignored real_cloud --nocapture
#[cfg(test)]
mod real_cloud_tests {
    use super::*;

    #[test]
    #[ignore]
    fn real_cloud_root_counts_dataless_by_stat_only() {
        let Ok(root) = std::env::var("BBAMA_REAL_CLOUD_ROOT") else { return };
        let empty_home = std::env::temp_dir().join(format!("bbama-empty-home-{}", std::process::id()));
        std::fs::create_dir_all(&empty_home).unwrap();
        let cfg = ScanConfig { extra_included_dirs: vec![root], ..ScanConfig::default() };
        // Empty `existing` => the scanner never hashes anything; it only stats.
        let diff = scan_diff_lockfree(&HashMap::new(), &empty_home, &cfg);
        println!(
            "REAL scanned_total={} placeholders={} native={} kordoc={}",
            diff.scanned_total,
            diff.placeholder_files.len(),
            diff.native_files.len(),
            diff.kordoc_files.len()
        );
        for p in diff.placeholder_files.iter().take(5) {
            println!("REAL placeholder {}", p);
        }
        // Index one placeholder into an in-memory DB: must use the fingerprint, not read the file.
        if let Some(p) = diff.placeholder_files.first() {
            let mut db = crate::db::Database::open_in_memory().unwrap();
            let parsed = crate::parser::markdown::parse_native_file(Path::new(p), &empty_home).unwrap();
            assert!(parsed.preview.is_empty() && parsed.sections.is_empty());
            let up = db.upsert_parsed_document(&parsed).unwrap();
            let hash: String = db.conn.query_row(
                "SELECT content_hash FROM documents WHERE id = ?1", [up.doc_id], |r| r.get(0)).unwrap();
            println!("REAL upserted placeholder hash={}", hash);
            assert!(hash.starts_with(DATALESS_HASH_PREFIX));
            assert!(is_dataless_path(Path::new(p)), "file must still be online-only (not downloaded)");
        }
        std::fs::remove_dir_all(&empty_home).ok();
    }
}
