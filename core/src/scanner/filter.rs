use std::collections::HashSet;
use std::path::Path;

use crate::models::ScanConfig;

pub const DEFAULT_EXCLUDED_DIR_NAMES: &[&str] = &[
    "Library",
    "Google Drive",
    "Dropbox",
    "OneDrive",
    "Applications",
    "Movies",
    "Music",
    "Pictures",
    "Public",
    "node_modules",
    "build",
    "dist",
    "target",
    "DerivedData",
    "Pods",
    "venv",
    "site-packages",
    "__pycache__",
    "vendor",
    "Trash",
    "Caches",
    "cache",
    "temp",
    "tmp",
    "sessions",
    "testdata",
    "fixtures",
    "coverage",
    "htmlcov",
    "logs",
    "bower_components",
];

pub const NATIVE_EXTENSIONS: &[&str] = &["md", "txt", "csv", "html", "htm"];

pub const KORDOC_EXTENSIONS: &[&str] = &[
    "hwp", "hwpx", "pdf", "docx", "doc", "xlsx", "xls", "pptx", "ppt", "rtf",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FileParserKind {
    Native,
    Kordoc,
}

pub struct PathFilter {
    excluded_dir_names: HashSet<String>,
    extra_excluded_prefixes: Vec<std::path::PathBuf>,
    allowed_exts: HashSet<String>,
    pub max_file_size_bytes: u64,
}

impl PathFilter {
    pub fn from_config(config: &ScanConfig) -> Self {
        let disabled: HashSet<&str> = config
            .disabled_default_excludes
            .iter()
            .map(|s| s.as_str())
            .collect();
        let excluded_dir_names: HashSet<String> = DEFAULT_EXCLUDED_DIR_NAMES
            .iter()
            .filter(|name| !disabled.contains(**name))
            .map(|s| s.to_string())
            .collect();

        let extra_excluded_prefixes: Vec<std::path::PathBuf> = config
            .extra_excluded_dirs
            .iter()
            .filter_map(|s| super::walker::expand_root(s))
            .flat_map(|path| {
                let resolved = path.canonicalize().ok();
                std::iter::once(path).chain(resolved)
            })
            .collect();

        let allowed_exts: HashSet<String> = if config.allowed_extensions.is_empty() {
            NATIVE_EXTENSIONS
                .iter()
                .chain(KORDOC_EXTENSIONS.iter())
                .map(|s| s.to_string())
                .collect()
        } else {
            config
                .allowed_extensions
                .iter()
                .map(|s| s.trim_start_matches('.').to_lowercase())
                .collect()
        };

        Self {
            excluded_dir_names,
            extra_excluded_prefixes,
            allowed_exts,
            max_file_size_bytes: config.max_file_size_bytes,
        }
    }

    pub fn explicitly_excluded(&self, path: &Path) -> bool {
        self.extra_excluded_prefixes.iter().any(|prefix| path.starts_with(prefix))
    }

    pub fn should_descend_dir(&self, path: &Path, is_root: bool) -> bool {
        if is_root {
            return true;
        }
        let Some(name) = path.file_name().and_then(|s| s.to_str()) else {
            return false;
        };
        if name.starts_with('.') {
            return false;
        }
        if self.excluded_dir_names.contains(name) {
            return false;
        }
        // Skip Go module cache (~/go/pkg) and similar language package caches
        let path_str = path.to_string_lossy();
        if path_str.ends_with("/go/pkg") || path_str.contains("/go/pkg/") {
            return false;
        }
        // Skip macOS package bundles (.app, .xcodeproj, .framework, .photoslibrary, etc.)
        if let Some(ext) = path.extension().and_then(|s| s.to_str()) {
            let lower = ext.to_lowercase();
            if matches!(
                lower.as_str(),
                "app"
                    | "xcodeproj"
                    | "xcworkspace"
                    | "framework"
                    | "bundle"
                    | "photoslibrary"
                    | "musiclibrary"
                    | "tvlibrary"
                    | "pkg"
                    | "dmg"
                    | "sparsebundle"
            ) {
                return false;
            }
        }
        !self.explicitly_excluded(path)
    }

    pub fn classify_file(&self, path: &Path) -> Option<FileParserKind> {
        let name = path.file_name()?.to_str()?;
        if name.starts_with('.') || name.starts_with("~$") {
            return None;
        }
        let ext = path.extension()?.to_str()?.to_lowercase();
        if !self.allowed_exts.contains(&ext) {
            return None;
        }
        if NATIVE_EXTENSIONS.contains(&ext.as_str()) {
            Some(FileParserKind::Native)
        } else {
            Some(FileParserKind::Kordoc)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn filter(allowed: &[&str]) -> PathFilter {
        PathFilter::from_config(&ScanConfig {
            allowed_extensions: allowed.iter().map(|s| s.to_string()).collect(),
            ..ScanConfig::default()
        })
    }

    #[test]
    fn html_is_native_case_insensitively() {
        let f = filter(&[]);
        for name in ["/x/a.html", "/x/a.htm", "/x/A.HTM", "/x/b.Html"] {
            assert_eq!(f.classify_file(Path::new(name)), Some(FileParserKind::Native), "{name}");
        }
        assert_eq!(f.classify_file(Path::new("/x/a.md")), Some(FileParserKind::Native));
        assert_eq!(f.classify_file(Path::new("/x/a.pdf")), Some(FileParserKind::Kordoc));
    }

    #[test]
    fn html_respects_allowed_extensions() {
        let only_md = filter(&["md"]);
        assert_eq!(only_md.classify_file(Path::new("/x/a.html")), None);
        let with_html = filter(&["md", ".HTML"]);
        assert_eq!(with_html.classify_file(Path::new("/x/a.html")), Some(FileParserKind::Native));
        assert_eq!(with_html.classify_file(Path::new("/x/a.htm")), None);
        assert_eq!(with_html.classify_file(Path::new("/x/.hidden.html")), None);
    }
}
