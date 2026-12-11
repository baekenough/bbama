// Image OCR is opt-in: image files reach the parser queue only when the app adds their
// extensions to `allowed_extensions` (Settings → 이미지·스캔 문서 글자 검색).
use std::collections::HashMap;

use crate::models::ScanConfig;
use crate::scanner::walker::scan_diff_lockfree;

fn temp_home(tag: &str) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!("bbama-ocr-scan-{}-{}", tag, std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(dir.join("Desktop")).unwrap();
    std::fs::create_dir_all(dir.join("Pictures")).unwrap();
    for (p, body) in [
        ("Desktop/스크린샷 2026-12-11.png", "png"),
        ("Desktop/영수증.JPG", "jpg"),
        ("Desktop/메모.md", "# 메모"),
        ("Desktop/계약서.pdf", "%PDF"),
        ("Pictures/가족사진.heic", "heic"),
    ] {
        std::fs::write(dir.join(p), body).unwrap();
    }
    dir
}

fn names(v: &[String]) -> Vec<String> {
    let mut n: Vec<String> = v
        .iter()
        .map(|p| std::path::Path::new(p).file_name().unwrap().to_string_lossy().to_string())
        .collect();
    n.sort();
    n
}

const DOC_EXTS: &[&str] = &[
    "hwp", "hwpx", "pdf", "docx", "doc", "xlsx", "xls", "pptx", "ppt", "md", "txt", "rtf", "csv",
];

#[test]
fn images_are_not_scanned_by_default() {
    let home = temp_home("off");
    let cfg = ScanConfig {
        allowed_extensions: DOC_EXTS.iter().map(|s| s.to_string()).collect(),
        ..ScanConfig::default()
    };
    let diff = scan_diff_lockfree(&HashMap::new(), &home, &cfg);
    assert_eq!(names(&diff.kordoc_files), vec!["계약서.pdf"]);
    assert_eq!(names(&diff.native_files), vec!["메모.md"]);
    // Empty list = built-in defaults, which never include images either.
    let diff = scan_diff_lockfree(&HashMap::new(), &home, &ScanConfig::default());
    assert_eq!(names(&diff.kordoc_files), vec!["계약서.pdf"]);
    let _ = std::fs::remove_dir_all(&home);
}

#[test]
fn enabled_images_go_to_the_parser_queue_and_excluded_folders_still_apply() {
    let home = temp_home("on");
    let mut exts: Vec<String> = DOC_EXTS.iter().map(|s| s.to_string()).collect();
    exts.extend(["jpg", "jpeg", "png", "heic", "heif", "tif", "tiff", "webp"].map(String::from));
    let cfg = ScanConfig { allowed_extensions: exts, ..ScanConfig::default() };
    let diff = scan_diff_lockfree(&HashMap::new(), &home, &cfg);
    // Upper-case extension matched; ~/Pictures stays excluded.
    assert_eq!(names(&diff.kordoc_files), vec!["계약서.pdf", "스크린샷 2026-12-11.png", "영수증.JPG"]);

    // Turning the option off again: indexed images are no longer seen -> reported as deleted.
    let mut existing = HashMap::new();
    for p in &diff.kordoc_files {
        existing.insert(p.clone(), (3i64, 0.0f64, String::new(), "ok".to_string()));
    }
    let cfg_off = ScanConfig {
        allowed_extensions: DOC_EXTS.iter().map(|s| s.to_string()).collect(),
        ..ScanConfig::default()
    };
    let off = scan_diff_lockfree(&existing, &home, &cfg_off);
    assert_eq!(names(&off.deleted_paths), vec!["스크린샷 2026-12-11.png", "영수증.JPG"]);
    let _ = std::fs::remove_dir_all(&home);
}
