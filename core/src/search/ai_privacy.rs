//! Helpers that keep user-chosen folders and partial numbers out of AI prompts.

use crate::search::hangul::normalize_hangul_nfc;

/// Normalizes user-supplied "never send to AI" folders: trims whitespace and trailing slashes,
/// expands a leading `~`, NFC-normalizes Hangul (APFS paths may be NFD), and drops empty / relative entries.
pub fn normalize_excluded_dirs(dirs: &[String]) -> Vec<String> {
    let home = std::env::var("HOME").unwrap_or_default();
    let mut out: Vec<String> = Vec::new();
    for raw in dirs {
        let mut d = raw.trim().to_string();
        if d == "~" {
            d = home.clone();
        } else if let Some(rest) = d.strip_prefix("~/") {
            d = format!("{}/{}", home.trim_end_matches('/'), rest);
        }
        while d.len() > 1 && d.ends_with('/') {
            d.pop();
        }
        if !d.starts_with('/') {
            continue;
        }
        let d = normalize_hangul_nfc(&d);
        if !out.contains(&d) {
            out.push(d);
        }
    }
    out
}

/// True when `path` is one of `dirs` or lies inside one of them.
/// Matches on path-component boundaries: `/a/b` covers `/a/b` and `/a/b/x.pdf`, never `/a/bc/x.pdf`.
/// `dirs` must come from [`normalize_excluded_dirs`].
pub fn is_under_any_dir(path: &str, dirs: &[String]) -> bool {
    if dirs.is_empty() {
        return false;
    }
    let p = normalize_hangul_nfc(path);
    dirs.iter().any(|d| {
        if d == "/" {
            return true;
        }
        p == *d || (p.starts_with(d.as_str()) && p.as_bytes().get(d.len()) == Some(&b'/'))
    })
}

/// Resolve each distinct parent once per request. If an indexed folder is
/// offline, we cannot establish that it is outside the user's exclusions.
pub struct Exclusions {
    dirs: Vec<String>,
    parents: std::collections::HashMap<std::path::PathBuf, bool>,
}

impl Exclusions {
    pub fn new(raw: &[String]) -> Self {
        let mut dirs = normalize_excluded_dirs(raw);
        for dir in dirs.clone() {
            if let Ok(target) = std::fs::canonicalize(dir) {
                let physical = normalize_hangul_nfc(&target.to_string_lossy());
                if !dirs.contains(&physical) {
                    dirs.push(physical);
                }
            }
        }
        Self { dirs, parents: Default::default() }
    }

    pub fn is_empty(&self) -> bool {
        self.dirs.is_empty()
    }

    pub fn excludes(&mut self, path: &str) -> bool {
        if self.is_empty() {
            return false;
        }
        if is_under_any_dir(path, &self.dirs) {
            return true;
        }
        let Some(parent) = std::path::Path::new(path).parent() else { return true };
        *self.parents.entry(parent.to_path_buf()).or_insert_with(|| {
            parent.canonicalize().map_or(true, |physical| {
                is_under_any_dir(&physical.to_string_lossy(), &self.dirs)
            })
        })
    }
}

fn is_number_char(c: char) -> bool {
    c.is_ascii_digit() || matches!(c, '-' | '.' | '*' | ' ')
}

/// Like `truncate_chars`, but if the cut lands inside a number (e.g. `900101-12|34567`) the partial
/// number is dropped, so a truncated catalog field never carries a fragment of an ID the Swift-side
/// masker can no longer recognize.
pub fn truncate_chars_whole_numbers(s: &str, max_chars: usize) -> String {
    let chars: Vec<char> = s.chars().collect();
    if chars.len() <= max_chars {
        return s.to_string();
    }
    let mut kept: Vec<char> = chars[..max_chars].to_vec();
    let next = chars[max_chars];
    let cut_inside_number = next.is_ascii_digit()
        && kept.last().map(|c| c.is_ascii_digit() || matches!(c, '-' | '.' | '*')).unwrap_or(false);
    if cut_inside_number {
        while let Some(&c) = kept.last() {
            if is_number_char(c) {
                kept.pop();
            } else {
                break;
            }
        }
    }
    kept.into_iter().collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn excluded_dir_matching_respects_component_boundaries() {
        let dirs = normalize_excluded_dirs(&["/Users/a/OneDrive/02.위탁/".to_string()]);
        assert_eq!(dirs, vec!["/Users/a/OneDrive/02.위탁".to_string()]);
        assert!(is_under_any_dir("/Users/a/OneDrive/02.위탁", &dirs));
        assert!(is_under_any_dir("/Users/a/OneDrive/02.위탁/계약서.hwp", &dirs));
        assert!(is_under_any_dir("/Users/a/OneDrive/02.위탁/sub/x.pdf", &dirs));
        assert!(!is_under_any_dir("/Users/a/OneDrive/02.위탁2/x.pdf", &dirs));
        assert!(!is_under_any_dir("/Users/a/OneDrive/02.위/x.pdf", &dirs));
        assert!(!is_under_any_dir("/Users/a/OneDrive/x.pdf", &dirs));
        assert!(!is_under_any_dir("/Users/a/OneDrive/02.위탁/x.pdf", &[]));
    }

    #[test]
    fn excluded_dir_matching_handles_nfd_paths_and_tilde() {
        // "위탁" written in NFD (as APFS may store it)
        let nfd = "/Users/a/\u{110B}\u{1171}\u{1110}\u{1161}\u{11A8}";
        let dirs = normalize_excluded_dirs(&["/Users/a/위탁".to_string()]);
        assert!(is_under_any_dir(&format!("{}/a.pdf", nfd), &dirs));
        let dirs_nfd = normalize_excluded_dirs(&[nfd.to_string()]);
        assert!(is_under_any_dir("/Users/a/위탁/a.pdf", &dirs_nfd));

        let home = std::env::var("HOME").unwrap();
        let tilde = normalize_excluded_dirs(&["~/Secret".to_string(), "  ".to_string(), "relative/x".to_string()]);
        assert_eq!(tilde, vec![format!("{}/Secret", home.trim_end_matches('/'))]);
    }

    #[test]
    fn exclusions_apply_to_both_names_and_skip_inaccessible_parents() {
        let home = std::env::temp_dir().join(format!("bbama-ai-alias-{}", std::process::id()));
        let real = home.join("private");
        let sibling = home.join("private2");
        let alias = home.join("alias");
        std::fs::create_dir_all(&real).unwrap();
        std::fs::create_dir_all(&sibling).unwrap();
        std::os::unix::fs::symlink(&real, &alias).unwrap();
        for dir in [&alias, &real] {
            let mut excluded = Exclusions::new(&[dir.to_string_lossy().into_owned()]);
            for path in [&real, &alias, &home.join("offline")] {
                assert!(excluded.excludes(&path.join("test.md").to_string_lossy()));
            }
            assert!(!excluded.excludes(&sibling.join("test.md").to_string_lossy()));
        }
        std::fs::remove_dir_all(home).unwrap();
    }

    #[test]
    fn truncation_never_leaves_a_partial_number() {
        assert_eq!(truncate_chars_whole_numbers("주민 900101-1234567 끝", 12), "주민");
        assert_eq!(truncate_chars_whole_numbers("계좌 110-123-456789", 9), "계좌");
        // Cut between words: unchanged behavior
        assert_eq!(truncate_chars_whole_numbers("가나다 라마바", 4), "가나다 ");
        // Short strings untouched
        assert_eq!(truncate_chars_whole_numbers("2026-12-11", 20), "2026-12-11");
        // Cut right after a complete number (next char is not a digit): kept
        assert_eq!(truncate_chars_whole_numbers("금액 1500 원입니다", 7), "금액 1500");
    }
}
