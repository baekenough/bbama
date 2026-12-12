import Foundation

/// Where ⌘Y should send the selected launcher row.
enum PreviewRoute: Equatable {
    /// bbama's own preview of the text it extracted while indexing.
    case text(docId: Int64)
    /// macOS Quick Look.
    case quickLook(path: String)
    case none
}

/// Decides between Quick Look and bbama's text preview, and builds the preview's messages.
enum TextPreviewPolicy {
    /// Formats macOS Quick Look cannot render. Everything else bbama indexes (PDF, Office, md/txt/csv,
    /// RTF and legacy doc/xls/ppt) has a built-in Quick Look generator, so it keeps using Quick Look.
    static let textPreviewExtensions: Set<String> = ["hwp", "hwpx"]

    static func route(
        path: String?,
        ext: String?,
        docId: Int64?,
        fileExists: Bool,
        forceText: Bool = false
    ) -> PreviewRoute {
        guard let path else { return .none }
        guard let docId else {
            // Apps and other non-indexed rows: Quick Look only.
            return fileExists ? .quickLook(path: path) : .none
        }
        let normalizedExt = (ext?.isEmpty == false ? ext! : (path as NSString).pathExtension).lowercased()
        if forceText || textPreviewExtensions.contains(normalizedExt) {
            return .text(docId: docId)
        }
        // Moved or deleted since indexing: Quick Look has nothing to show, the stored text still exists.
        if !fileExists {
            return .text(docId: docId)
        }
        return .quickLook(path: path)
    }

    /// Message shown instead of an empty body, or nil when there is text to show.
    static func emptyMessage(for doc: DocumentTextDTO, composedText: String? = nil) -> String? {
        if !doc.found {
            return "인덱스에 없는 문서입니다. 아직 인덱싱되지 않았거나 삭제되었을 수 있어요."
        }
        if doc.parse_status != "ok" {
            let reason = doc.parse_error?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return reason.isEmpty
                ? "이 문서는 본문을 추출하지 못했습니다."
                : "이 문서는 본문을 추출하지 못했습니다.\n\(reason)"
        }
        // Judge by what will actually be shown (empty table markup counts as no text).
        let shown = composedText ?? ComposedPreviewText.compose(doc.sections).text
        if shown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "추출된 본문이 없습니다. 스캔 이미지로만 된 문서이거나 내용이 비어 있을 수 있어요."
        }
        return nil
    }

    /// Banner text when the core returned only the beginning of a long document.
    static func truncationNotice(for doc: DocumentTextDTO) -> String? {
        guard doc.truncated else { return nil }
        return "앞부분 \(formatCount(doc.returned_chars))자만 표시합니다 (전체 \(formatCount(doc.total_chars))자). 전체 내용은 ↩로 열어 확인하세요."
    }

    /// The indexer itself keeps only part of long documents (kordoc worker: first 40,000 characters,
    /// at most 8,000 per section; native md/txt: 30,000 / 8,000). When the stored text looks cut there,
    /// say so, because the core cannot know how long the original was.
    static let indexedSectionCap = 8_000
    static let indexedDocumentCapHint = 29_000

    static func indexCapNotice(for doc: DocumentTextDTO) -> String? {
        guard !doc.truncated else { return nil }
        let sectionCut = doc.sections.contains { $0.content.count >= indexedSectionCap }
        guard sectionCut || doc.total_chars >= indexedDocumentCapHint else { return nil }
        return "색인할 때 저장한 본문만 보여줍니다. 긴 문서는 일부 내용이 빠져 있을 수 있어요. 전체 내용은 ↩로 열어 확인하세요."
    }

    static func formatCount(_ n: Int) -> String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        return f.string(from: NSNumber(value: n)) ?? String(n)
    }
}

/// Everything the preview pane needs, computed once off the main thread when the text arrives.
struct LoadedTextPreview: Equatable, Sendable {
    let doc: DocumentTextDTO
    let composed: ComposedPreviewText
    let emptyMessage: String?
    let notice: String?

    init(doc: DocumentTextDTO) {
        self.doc = doc
        self.composed = ComposedPreviewText.compose(doc.sections)
        self.emptyMessage = TextPreviewPolicy.emptyMessage(for: doc, composedText: composed.text)
        self.notice = TextPreviewPolicy.truncationNotice(for: doc) ?? TextPreviewPolicy.indexCapNotice(for: doc)
    }
}

/// Plain text of the preview plus where the section headings are, so the view can style them.
struct ComposedPreviewText: Equatable, Sendable {
    let text: String
    let headingRanges: [NSRange]

    static func compose(_ sections: [DocumentTextSectionDTO]) -> ComposedPreviewText {
        let out = NSMutableString()
        var headings: [NSRange] = []
        for section in sections {
            let heading = section.heading.trimmingCharacters(in: .whitespacesAndNewlines)
            let content = PreviewTextCleaner.readable(section.content).trimmingCharacters(in: .newlines)
            if heading.isEmpty && content.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            if out.length > 0 { out.append("\n\n") }
            if !heading.isEmpty {
                headings.append(NSRange(location: out.length, length: (heading as NSString).length))
                out.append(heading)
                if !content.isEmpty { out.append("\n") }
            }
            out.append(content)
        }
        return ComposedPreviewText(text: out as String, headingRanges: headings)
    }
}

/// kordoc stores tables as HTML (`<table><tr><td>…`, needed for merged cells) or GFM pipe tables.
/// Turn both into plain rows with " │ " between cells so HWP tables (견적서, 기안문) stay readable.
enum PreviewTextCleaner {
    static let cellSeparator = " │ "

    static func readable(_ raw: String) -> String {
        guard raw.contains("<") || raw.contains("|") || raw.contains("&") else { return raw }
        var s = raw
        let rules: [(String, String)] = [
            ("(?i)<br\\s*/?>", "\n"),
            ("(?i)</t[hd]>\\s*<t[hd](\\s[^>]*)?>", cellSeparator),
            ("(?i)</?t[hd](\\s[^>]*)?>", ""),
            ("(?i)</tr>[ \\t]*\\n?", "\n"),
            ("(?i)<tr(\\s[^>]*)?>", ""),
            ("(?i)</?(table|thead|tbody|tfoot|colgroup|caption)(\\s[^>]*)?>", ""),
            ("(?i)<col(\\s[^>]*)?/?>", ""),
        ]
        for (pattern, template) in rules {
            s = s.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
        }
        for (entity, char) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&nbsp;", " "), ("&amp;", "&")] {
            s = s.replacingOccurrences(of: entity, with: char)
        }

        var lines: [String] = []
        for line in s.components(separatedBy: "\n") {
            var l = line.trimmingCharacters(in: .whitespaces)
            // GFM separator row: | --- | :---: |
            if l.contains("-"), l.range(of: "^\\|?\\s*:?-{3,}:?\\s*(\\|\\s*:?-{3,}:?\\s*)*\\|?$", options: .regularExpression) != nil {
                continue
            }
            // GFM row: | a | b |
            if l.hasPrefix("|"), l.hasSuffix("|"), l.count >= 2 {
                l = String(l.dropFirst().dropLast())
                    .components(separatedBy: "|")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .joined(separator: cellSeparator)
            }
            // A table row whose cells are all empty.
            if !l.isEmpty, l.replacingOccurrences(of: "│", with: "").trimmingCharacters(in: .whitespaces).isEmpty {
                continue
            }
            lines.append(l)
        }
        var out = lines.joined(separator: "\n")
        while out.contains("\n\n\n") {
            out = out.replacingOccurrences(of: "\n\n\n", with: "\n\n")
        }
        return out
    }
}

/// Finds the launcher query's terms in the preview text.
enum PreviewHighlighter {
    static let maxTerms = 8

    /// Whitespace-separated terms, NFC-normalized, deduplicated, longest first.
    /// Drops one-character terms (they would light up most of a Korean document) and
    /// choseong-only terms like "ㄱㅈㅅ" (they match file names fuzzily, not body text).
    static func terms(from query: String) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in query.precomposedStringWithCanonicalMapping.split(whereSeparator: { $0.isWhitespace }) {
            let term = String(raw).trimmingCharacters(in: .punctuationCharacters)
            guard term.count >= 2, !isChoseongOnly(term) else { continue }
            let key = term.lowercased()
            if seen.insert(key).inserted { result.append(term) }
        }
        return Array(result.sorted { $0.count > $1.count }.prefix(maxTerms))
    }

    /// Case-insensitive, non-overlapping matches in document order, at most `limit`.
    static func ranges(of terms: [String], in text: String, limit: Int = 2000) -> [NSRange] {
        guard !terms.isEmpty, !text.isEmpty, limit > 0 else { return [] }
        // NSRange offsets must refer to the exact UTF-16 buffer displayed by NSTextView.
        let ns = text as NSString
        var found: [NSRange] = []
        for term in terms {
            var search = NSRange(location: 0, length: ns.length)
            while search.length > 0 {
                let r = ns.range(of: term, options: [.caseInsensitive], range: search)
                if r.location == NSNotFound { break }
                found.append(r)
                let next = r.location + max(r.length, 1)
                search = NSRange(location: next, length: ns.length - next)
                if found.count >= limit * 2 { break }
            }
        }
        // Longest-first terms: keep a range only if it does not overlap one already kept.
        found.sort { $0.location == $1.location ? $0.length > $1.length : $0.location < $1.location }
        var merged: [NSRange] = []
        for r in found {
            if let last = merged.last, r.location < last.location + last.length { continue }
            merged.append(r)
            if merged.count >= limit { break }
        }
        return merged
    }

    private static func isChoseongOnly(_ s: String) -> Bool {
        s.unicodeScalars.allSatisfy { (0x3131...0x314E).contains($0.value) }
    }
}
