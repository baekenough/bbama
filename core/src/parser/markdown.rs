use std::path::Path;

use crate::db::DbResult;
use crate::db::documents::truncate_chars;
use crate::models::{ParsedDocInput, SectionInput};

/// Parse native text formats (.md, .txt, .csv, .html, .htm) directly in Rust with heading-aware section splitting.
pub fn parse_native_file(file_path: &Path, home_path: &Path) -> DbResult<ParsedDocInput> {
    // Cloud placeholder (online-only): reading it would download it. Index name/path only.
    if crate::scanner::walker::is_dataless_path(file_path) {
        return Ok(ParsedDocInput {
            path: file_path.to_string_lossy().to_string(),
            home_path: home_path.to_string_lossy().to_string(),
            title: None,
            toc: vec![],
            has_tables: false,
            preview: String::new(),
            sections: vec![],
        });
    }
    let bytes = std::fs::read(file_path)?;
    let text = String::from_utf8_lossy(&bytes).to_string();
    let ext = file_path
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .to_lowercase();

    let mut html_preview: Option<String> = None;
    let (title, toc, has_tables, sections) = if ext == "md" {
        parse_markdown_sections(&text)
    } else if ext == "html" || ext == "htm" {
        let parsed = crate::parser::html::parse_html(&text);
        html_preview = Some(truncate_chars(&parsed.preview, 800));
        (parsed.title, parsed.toc, parsed.has_tables, parsed.sections)
    } else if ext == "csv" {
        let preview_lines: Vec<&str> = text.lines().take(200).collect();
        let content = truncate_chars(&preview_lines.join("\n"), 30_000);
        let first_header = text.lines().next().unwrap_or("").trim().to_string();
        let toc = if first_header.is_empty() {
            vec![]
        } else {
            vec![truncate_chars(&first_header, 120)]
        };
        (
            None,
            toc,
            true,
            vec![SectionInput {
                heading_path: String::new(),
                content,
                has_table: true,
            }],
        )
    } else {
        let content = truncate_chars(&text, 30_000);
        (
            None,
            vec![],
            false,
            vec![SectionInput {
                heading_path: String::new(),
                content,
                has_table: false,
            }],
        )
    };

    let preview = html_preview.unwrap_or_else(|| truncate_chars(text.trim(), 800));

    Ok(ParsedDocInput {
        path: file_path.to_string_lossy().to_string(),
        home_path: home_path.to_string_lossy().to_string(),
        title,
        toc,
        has_tables,
        preview,
        sections,
    })
}

pub fn parse_markdown_sections(md: &str) -> (Option<String>, Vec<String>, bool, Vec<SectionInput>) {
    let mut title: Option<String> = None;
    let mut toc: Vec<String> = Vec::new();
    let mut heading_stack: Vec<(usize, String)> = Vec::new();
    let mut sections: Vec<SectionInput> = Vec::new();

    let mut current_heading_path = String::new();
    let mut current_lines: Vec<String> = Vec::new();
    let mut current_has_table = false;
    let mut any_table = false;
    let mut in_code_fence = false;

    for line in md.lines() {
        let trimmed = line.trim();
        if trimmed.starts_with("```") {
            in_code_fence = !in_code_fence;
            current_lines.push(line.to_string());
            continue;
        }

        if !in_code_fence {
            if let Some((level, heading_text)) = parse_atx_heading(trimmed) {
                // Flush previous section
                let body = current_lines.join("\n").trim().to_string();
                if !body.is_empty() || !current_heading_path.is_empty() {
                    sections.push(SectionInput {
                        heading_path: current_heading_path.clone(),
                        content: truncate_chars(&body, 8_000),
                        has_table: current_has_table,
                    });
                }
                current_lines.clear();
                current_has_table = false;

                if title.is_none() && level == 1 {
                    title = Some(heading_text.clone());
                }
                if toc.len() < 30 {
                    toc.push(heading_text.clone());
                }

                while let Some((top_lvl, _)) = heading_stack.last() {
                    if *top_lvl >= level {
                        heading_stack.pop();
                    } else {
                        break;
                    }
                }
                heading_stack.push((level, heading_text));
                current_heading_path = heading_stack
                    .iter()
                    .map(|(_, h)| h.as_str())
                    .collect::<Vec<_>>()
                    .join(" > ");
                continue;
            }

            if trimmed.starts_with('|') && trimmed.ends_with('|') && trimmed.matches('|').count() >= 2
            {
                current_has_table = true;
                any_table = true;
            }
        }

        current_lines.push(line.to_string());
    }

    let tail = current_lines.join("\n").trim().to_string();
    if !tail.is_empty() || sections.is_empty() {
        sections.push(SectionInput {
            heading_path: current_heading_path,
            content: truncate_chars(&tail, 8_000),
            has_table: current_has_table,
        });
    }

    (title, toc, any_table, sections)
}

fn parse_atx_heading(trimmed: &str) -> Option<(usize, String)> {
    let hashes = trimmed.bytes().take_while(|&b| b == b'#').count();
    if hashes == 0 || hashes > 6 {
        return None;
    }
    let rest = trimmed.get(hashes..)?;
    if !rest.starts_with(' ') && !rest.starts_with('\t') {
        return None;
    }
    let text = rest.trim().trim_end_matches('#').trim();
    if text.is_empty() {
        return None;
    }
    Some((hashes, text.to_string()))
}
