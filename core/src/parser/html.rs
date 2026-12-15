//! Streaming HTML text extraction (.html / .htm) built on `lol_html`.
//!
//! The rewriter runs with a no-op sink, so no output document is built: handlers only collect
//! text. Rules:
//! - text inside `script`, `style`, `noscript` and `template` is dropped, and only `Data`/`RCData`
//!   text is kept (so `if (a<b)` inside a script can never leak or swallow what follows),
//! - every other text node is kept (head `<title>`, SVG `<text>`/`<title>`/`<desc>`, `<pre>`),
//! - block elements end the current line; each text run is entity-decoded and whitespace-collapsed,
//! - `h1`-`h6` split the body into sections with a markdown-style `heading_path`,
//! - attributes are never indexed.
//!
//! Extraction never fails: on a rewriter error the text collected so far is returned.

use std::cell::RefCell;
use std::rc::Rc;

use lol_html::html_content::{EndTag, TextType};
use lol_html::{HtmlRewriter, Settings, doc_text, element};

use crate::db::documents::truncate_chars;
use crate::models::SectionInput;

/// Stop collecting once this many bytes of text have been extracted.
const MAX_EXTRACT_BYTES: usize = 2 * 1024 * 1024;
/// A single unflushed text run never grows past this (one giant `<pre>`).
const MAX_RUN_BYTES: usize = 512 * 1024;
/// Per-section content cap (same as markdown sections).
const SECTION_MAX_CHARS: usize = 8_000;
/// Per-document body cap (same as the txt branch).
const DOC_MAX_CHARS: usize = 30_000;
/// Section bodies stop growing past this many bytes (SECTION_MAX_CHARS * 4 bytes/char + slack).
const SECTION_BODY_MAX_BYTES: usize = SECTION_MAX_CHARS * 4 + 64;
const PREVIEW_MAX_BYTES: usize = 4_000;
const TITLE_MAX_CHARS: usize = 200;
const TOC_ENTRY_MAX_CHARS: usize = 120;
const TOC_MAX_ENTRIES: usize = 30;

/// Result of extracting an HTML document, shaped like the markdown parser's output.
#[derive(Debug, Default, Clone)]
pub struct ParsedHtml {
    pub title: Option<String>,
    pub toc: Vec<String>,
    pub has_tables: bool,
    pub sections: Vec<SectionInput>,
    /// Whitespace-collapsed leading text (not yet truncated to the stored preview length).
    pub preview: String,
}

fn is_skip(name: &str) -> bool {
    matches!(name, "script" | "style" | "noscript" | "template")
}

fn is_block(name: &str) -> bool {
    matches!(
        name,
        "address"
            | "article"
            | "aside"
            | "blockquote"
            | "body"
            | "br"
            | "caption"
            | "dd"
            | "details"
            | "div"
            | "dl"
            | "dt"
            | "fieldset"
            | "figcaption"
            | "figure"
            | "footer"
            | "form"
            | "h1"
            | "h2"
            | "h3"
            | "h4"
            | "h5"
            | "h6"
            | "head"
            | "header"
            | "hr"
            | "html"
            | "li"
            | "main"
            | "nav"
            | "ol"
            | "option"
            | "p"
            | "pre"
            | "section"
            | "summary"
            | "table"
            | "tbody"
            | "td"
            | "tfoot"
            | "th"
            | "thead"
            | "title"
            | "tr"
            | "ul"
            // SVG label-bearing elements.
            | "text"
            | "desc"
            | "foreignobject"
    )
}

fn heading_level(name: &str) -> Option<usize> {
    match name {
        "h1" => Some(1),
        "h2" => Some(2),
        "h3" => Some(3),
        "h4" => Some(4),
        "h5" => Some(5),
        "h6" => Some(6),
        _ => None,
    }
}

#[derive(Default)]
struct Extractor {
    /// Raw text of the current inline run; decoded and collapsed on the next block boundary.
    run: String,
    skip_depth: usize,
    svg_depth: usize,
    /// Set once the byte budget is spent: all later input is ignored.
    full: bool,
    extracted_bytes: usize,

    title_open: bool,
    title_done: bool,
    title: String,

    has_tables: bool,
    section_has_table: bool,

    /// Level of the heading being read, if any.
    heading: Option<usize>,
    heading_text: String,
    heading_stack: Vec<(usize, String)>,
    heading_path: String,

    body: String,
    sections: Vec<SectionInput>,
    emitted_chars: usize,
    toc: Vec<String>,
    preview: String,
}

impl Extractor {
    fn push_text(&mut self, raw: &str) {
        if self.full || self.run.len() >= MAX_RUN_BYTES {
            return;
        }
        self.run.push_str(raw);
    }

    /// Turns the pending run into one collapsed line.
    fn flush_run(&mut self) {
        if self.run.is_empty() {
            return;
        }
        let run = std::mem::take(&mut self.run);
        let decoded = html_escape::decode_html_entities(&run);
        let mut line = String::with_capacity(decoded.len());
        for word in decoded.split_whitespace() {
            if !line.is_empty() {
                line.push(' ');
            }
            line.push_str(word);
        }
        if !line.is_empty() {
            self.emit_line(&line);
        }
    }

    fn emit_line(&mut self, line: &str) {
        if self.full {
            return;
        }
        self.extracted_bytes += line.len() + 1;
        if self.extracted_bytes >= MAX_EXTRACT_BYTES {
            self.full = true;
        }
        if self.title_open && !self.title_done {
            if !self.title.is_empty() {
                self.title.push(' ');
            }
            self.title.push_str(line);
        }
        if self.preview.len() < PREVIEW_MAX_BYTES {
            let room = PREVIEW_MAX_BYTES - self.preview.len();
            let mut end = line.len().min(room);
            while !line.is_char_boundary(end) {
                end -= 1;
            }
            self.preview.push_str(&line[..end]);
            self.preview.push('\n');
        }
        if self.heading.is_some() {
            if !self.heading_text.is_empty() {
                self.heading_text.push(' ');
            }
            self.heading_text.push_str(line);
        } else if self.body.len() < SECTION_BODY_MAX_BYTES {
            self.body.push_str(line);
            self.body.push('\n');
        }
    }

    /// Ends the current line and closes any heading that is still open.
    fn block_boundary(&mut self) {
        self.flush_run();
        if self.heading.is_some() {
            self.finish_heading();
        }
    }

    fn finish_heading(&mut self) {
        let Some(level) = self.heading.take() else {
            return;
        };
        let text = std::mem::take(&mut self.heading_text);
        if text.is_empty() {
            return;
        }
        self.close_section(false);
        if self.toc.len() < TOC_MAX_ENTRIES {
            self.toc.push(truncate_chars(&text, TOC_ENTRY_MAX_CHARS));
        }
        while let Some((top, _)) = self.heading_stack.last() {
            if *top >= level {
                self.heading_stack.pop();
            } else {
                break;
            }
        }
        self.heading_stack.push((level, text));
        self.heading_path = self
            .heading_stack
            .iter()
            .map(|(_, h)| h.as_str())
            .collect::<Vec<_>>()
            .join(" > ");
    }

    /// Pushes the section collected so far. Empty, heading-less sections are dropped unless
    /// `force` (end of document with nothing else collected).
    fn close_section(&mut self, force: bool) {
        let body = std::mem::take(&mut self.body);
        let has_table = std::mem::take(&mut self.section_has_table);
        let body = body.trim();
        if body.is_empty() && self.heading_path.is_empty() && !force {
            return;
        }
        let remaining = DOC_MAX_CHARS.saturating_sub(self.emitted_chars);
        if remaining == 0 && !force {
            return;
        }
        let content = truncate_chars(body, SECTION_MAX_CHARS.min(remaining));
        self.emitted_chars += content.chars().count();
        self.sections.push(SectionInput {
            heading_path: self.heading_path.clone(),
            content,
            has_table,
        });
    }

    fn finish(&mut self) -> ParsedHtml {
        self.flush_run();
        self.finish_heading();
        self.close_section(self.sections.is_empty());
        let title = self.title.trim();
        let title = if title.is_empty() {
            None
        } else {
            Some(truncate_chars(title, TITLE_MAX_CHARS))
        };
        ParsedHtml {
            title,
            toc: std::mem::take(&mut self.toc),
            has_tables: self.has_tables,
            sections: std::mem::take(&mut self.sections),
            preview: std::mem::take(&mut self.preview).trim().to_string(),
        }
    }
}

/// Extracts searchable text, title, headings and sections from an HTML document.
///
/// Never panics and never fails: malformed markup yields whatever text could be recovered.
pub fn parse_html(html: &str) -> ParsedHtml {
    let html = html.strip_prefix('\u{feff}').unwrap_or(html);
    let state = Rc::new(RefCell::new(Extractor::default()));

    let element_state = Rc::clone(&state);
    let text_state = Rc::clone(&state);
    // Real-world HTML is full of parsing ambiguities; keep going instead of aborting.
    let settings = Settings::new()
        .with_strict(false)
        .append_element_content_handler(element!("*", move |el| {
            let name = el.tag_name();
            let name = name.as_str();
            let skip = is_skip(name);
            let block = is_block(name);
            let level = heading_level(name);
            let svg = name == "svg";
            let table = name == "table";
            if !(skip || block || svg) {
                return Ok(());
            }

            let mut is_doc_title = false;
            {
                let mut st = element_state.borrow_mut();
                if st.full {
                    return Ok(());
                }
                if block {
                    st.block_boundary();
                }
                if skip {
                    st.skip_depth += 1;
                }
                if svg {
                    st.svg_depth += 1;
                }
                if table {
                    st.has_tables = true;
                    st.section_has_table = true;
                }
                if let Some(level) = level {
                    st.heading = Some(level);
                    st.heading_text.clear();
                }
                if name == "title" && st.svg_depth == 0 && !st.title_done && !st.title_open {
                    st.title_open = true;
                    is_doc_title = true;
                }
            }

            let end_state = Rc::clone(&element_state);
            let end_handler: Box<dyn FnOnce(&mut EndTag<'_>) -> lol_html::HandlerResult> =
                Box::new(move |_| {
                    let mut st = end_state.borrow_mut();
                    if skip {
                        st.skip_depth = st.skip_depth.saturating_sub(1);
                    }
                    if svg {
                        st.svg_depth = st.svg_depth.saturating_sub(1);
                    }
                    if block {
                        st.block_boundary();
                    }
                    if is_doc_title {
                        st.title_open = false;
                        st.title_done = true;
                    }
                    Ok(())
                });
            if el.on_end_tag(end_handler).is_err() {
                // Void or self-closing element: it has no content, so undo the open-side state.
                let mut st = element_state.borrow_mut();
                if skip {
                    st.skip_depth = st.skip_depth.saturating_sub(1);
                }
                if svg {
                    st.svg_depth = st.svg_depth.saturating_sub(1);
                }
                if is_doc_title {
                    st.title_open = false;
                    st.title_done = true;
                }
            }
            Ok(())
        }))
        .append_document_content_handler(doc_text!(move |t| {
            let mut st = text_state.borrow_mut();
            if st.skip_depth == 0 && matches!(t.text_type(), TextType::Data | TextType::RCData) {
                st.push_text(t.as_str());
            }
            Ok(())
        }));

    {
        let mut rewriter = HtmlRewriter::new(settings, |_: &[u8]| {});
        // Errors keep whatever was collected before them.
        if rewriter.write(html.as_bytes()).is_ok() {
            let _ = rewriter.end();
        }
    }

    state.borrow_mut().finish()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn all_text(p: &ParsedHtml) -> String {
        p.sections
            .iter()
            .map(|s| s.content.as_str())
            .collect::<Vec<_>>()
            .join("\n")
    }

    #[test]
    fn drops_script_and_style_text() {
        let p = parse_html(
            "<html><head><style>.a{color:red}</style></head><body>\
             <p>before</p><script>if (a<b) { x = '<p>no</p>'; }</script>\
             <p>after</p><noscript>enable js</noscript><template><p>tpl</p></template>\
             <p>tail</p></body></html>",
        );
        let text = all_text(&p);
        assert!(text.contains("before"), "{text}");
        assert!(text.contains("after"), "{text}");
        assert!(text.contains("tail"), "{text}");
        for gone in ["color", "a<b", "no", "enable js", "tpl"] {
            assert!(!text.contains(gone), "{gone:?} leaked: {text}");
        }
    }

    #[test]
    fn keeps_svg_labels_pre_and_head_title() {
        let p = parse_html(
            "<html><head><title>Doc Title</title></head><body>\
             <svg><title>svg title</title><desc>svg desc</desc><text>Neo4j</text><text>OpenSearch</text></svg>\
             <pre>  line one\n  line two </pre></body></html>",
        );
        assert_eq!(p.title.as_deref(), Some("Doc Title"));
        let text = all_text(&p);
        for want in [
            "Doc Title",
            "svg title",
            "svg desc",
            "Neo4j",
            "OpenSearch",
            "line one",
            "line two",
        ] {
            assert!(text.contains(want), "missing {want:?}: {text}");
        }
        // The svg <title> must not replace the document title.
        assert!(!p.title.unwrap().contains("svg"));
    }

    #[test]
    fn svg_text_elements_are_separate_lines() {
        let p = parse_html("<svg><text>alpha</text><text>beta</text></svg>");
        let text = all_text(&p);
        assert!(text.contains("alpha\nbeta"), "{text:?}");
    }

    #[test]
    fn decodes_entities_and_collapses_whitespace() {
        let p = parse_html("<p>R&amp;D&nbsp;&lt;team&gt;\n\n   &#54620;&#44544; &copy;</p>");
        assert_eq!(all_text(&p), "R&D <team> 한글 ©");
    }

    #[test]
    fn inline_elements_do_not_break_lines() {
        let p = parse_html("<p>foo<b>bar</b> <i>baz</i></p><p>next</p>");
        assert_eq!(all_text(&p), "foobar baz\nnext");
    }

    #[test]
    fn title_is_trimmed_and_truncated() {
        let long = "x".repeat(500);
        let p = parse_html(&format!("<head><title>\n  {long}  \n</title></head>"));
        assert_eq!(p.title.unwrap().chars().count(), 200);
        assert_eq!(
            parse_html("<head><title>  </title></head><p>x</p>").title,
            None
        );
        assert_eq!(parse_html("<p>no title</p>").title, None);
    }

    #[test]
    fn headings_become_sections_and_toc() {
        let p = parse_html(
            "<body><p>intro</p><h1>Top</h1><p>top body</p>\
             <h2>Sub <em>A</em></h2><p>sub a</p><table><tr><td>cell</td></tr></table>\
             <h2>Sub B</h2><p>sub b</p><h1>Next</h1><p>next body</p></body>",
        );
        assert_eq!(p.toc, vec!["Top", "Sub A", "Sub B", "Next"]);
        assert!(p.has_tables);
        let paths: Vec<&str> = p.sections.iter().map(|s| s.heading_path.as_str()).collect();
        assert_eq!(paths, vec!["", "Top", "Top > Sub A", "Top > Sub B", "Next"]);
        assert_eq!(p.sections[0].content, "intro");
        assert_eq!(p.sections[1].content, "top body");
        assert!(p.sections[2].content.contains("sub a"));
        assert!(p.sections[2].has_table);
        assert!(!p.sections[3].has_table);
        assert_eq!(p.sections[4].content, "next body");
    }

    #[test]
    fn malformed_html_keeps_text_and_does_not_panic() {
        let cases = [
            "<p>one<p>two<li>three<li>four</ul></div>",
            "text with a stray < and a > and <3 hearts &amp",
            "<div><span>unclosed <b>bold",
            "</p></div>just closers",
            "<h2>unclosed heading<p>body text still here",
            "<a href=\"x<p>weird attr</p>",
            "<",
            "",
            "\u{feff}<p>bom</p>",
        ];
        for html in cases {
            let _ = parse_html(html);
        }
        let p = parse_html("<p>one<p>two<li>three<li>four</ul></div>");
        assert_eq!(all_text(&p), "one\ntwo\nthree\nfour");
        let p = parse_html("text with a stray < and a > and <3 hearts");
        let text = all_text(&p);
        assert!(text.contains("text with a stray"), "{text}");
        let p = parse_html("<h2>unclosed heading<p>body text still here");
        assert_eq!(p.toc, vec!["unclosed heading"]);
        assert!(all_text(&p).contains("body text still here"));
        assert_eq!(all_text(&parse_html("\u{feff}<p>bom</p>")), "bom");
    }

    #[test]
    fn empty_document_has_one_empty_section() {
        let p = parse_html("");
        assert_eq!(p.sections.len(), 1);
        assert!(p.sections[0].content.is_empty());
        assert!(p.title.is_none());
    }

    #[test]
    fn respects_document_and_section_caps() {
        let big = "word ".repeat(60_000); // 300k chars in one block
        let p = parse_html(&format!("<h1>A</h1><p>{big}</p><h1>B</h1><p>{big}</p>"));
        let total: usize = p.sections.iter().map(|s| s.content.chars().count()).sum();
        assert!(total <= DOC_MAX_CHARS, "total {total}");
        assert!(
            p.sections
                .iter()
                .all(|s| s.content.chars().count() <= SECTION_MAX_CHARS)
        );
        assert_eq!(p.toc, vec!["A", "B"]);
        assert!(p.preview.len() <= PREVIEW_MAX_BYTES + 1);
    }

    #[test]
    fn attributes_are_not_indexed() {
        let p = parse_html(
            "<p class=\"secret-class\" data-x=\"hidden-value\" title=\"tip\">visible</p>",
        );
        assert_eq!(all_text(&p), "visible");
    }

    #[test]
    fn parse_native_file_indexes_html_fixture() {
        let dir = std::env::temp_dir().join(format!("bbama-html-fixture-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("Report.HTML");
        std::fs::write(
            &file,
            "<!doctype html><html><head><meta charset=\"utf-8\"><title>Quarterly Report</title>\
             <style>body{margin:0}</style><script>var x = 1 < 2;</script></head>\
             <body><h1>Search stack</h1><p>We use Neo4j &amp; OpenSearch.</p>\
             <h2>Details</h2><table><tr><td>cell</td></tr></table></body></html>",
        )
        .unwrap();
        let parsed = crate::parser::markdown::parse_native_file(&file, &dir).unwrap();
        std::fs::remove_dir_all(&dir).ok();

        assert_eq!(parsed.title.as_deref(), Some("Quarterly Report"));
        assert_eq!(parsed.toc, vec!["Search stack", "Details"]);
        assert!(parsed.has_tables);
        assert!(
            parsed.preview.contains("Neo4j & OpenSearch"),
            "{}",
            parsed.preview
        );
        assert!(!parsed.preview.contains("margin"));
        let joined: String = parsed.sections.iter().map(|s| s.content.as_str()).collect();
        assert!(joined.contains("Neo4j & OpenSearch"));
        assert!(!joined.contains("var x"));
        assert_eq!(parsed.sections[1].heading_path, "Search stack");
    }

    /// Manual measurement against a real HTML file.
    ///
    /// Set `BBAMA_HTML_FIXTURE` to a file path and run with `--ignored --nocapture`.
    /// Skips (and passes) when the variable is unset/empty or the file is missing.
    #[test]
    #[ignore]
    fn measure_real_architecture_file() {
        let path = match std::env::var("BBAMA_HTML_FIXTURE") {
            Ok(p) if !p.trim().is_empty() => p,
            _ => {
                eprintln!("skipped: BBAMA_HTML_FIXTURE is not set");
                return;
            }
        };
        let Ok(bytes) = std::fs::read(&path) else {
            eprintln!("skipped: fixture file not found");
            return;
        };
        let html = String::from_utf8_lossy(&bytes);
        let started = std::time::Instant::now();
        let p = parse_html(&html);
        let elapsed = started.elapsed();
        let body: String = all_text(&p);
        println!("bytes={}", bytes.len());
        println!("elapsed={elapsed:?}");
        println!("title={:?}", p.title);
        println!("sections={}", p.sections.len());
        println!("toc={:?}", p.toc);
        println!("body_chars={}", body.chars().count());
        println!("has_tables={}", p.has_tables);
        println!(
            "preview={:?}",
            &p.preview.chars().take(200).collect::<String>()
        );
    }
}
