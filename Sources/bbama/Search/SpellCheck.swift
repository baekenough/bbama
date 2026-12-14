import Foundation

// Korean spell check from the launcher: "맞춤법 <문장>" (or "맞춤법" alone = clipboard text).
// Pure logic only (query parsing, Naver response parsing, result rows) so it can be unit-tested
// without AppKit or the network. The engines live in SpellCheckService.swift.

/// Which checker the launcher uses for "맞춤법 …".
enum SpellCheckEngine: String, Codable, CaseIterable, Identifiable, Sendable {
    /// No spell-check rows at all.
    case off
    /// macOS built-in spell checker (Korean dictionary). Runs on this Mac; word-level only, no spacing.
    case local
    /// Naver's web spell checker (the one behind the 맞춤법 검사기 search box). The text is sent to Naver.
    case naver

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: return "끄기"
        case .local: return "macOS 내장 검사기 (이 Mac에서만)"
        case .naver: return "네이버 맞춤법 검사기 (인터넷)"
        }
    }

    var shortName: String {
        switch self {
        case .off: return "꺼짐"
        case .local: return "macOS"
        case .naver: return "네이버"
        }
    }
}

/// What the user asked to check.
struct SpellCheckQuery: Equatable, Sendable {
    enum Source: Equatable, Sendable { case typed, clipboard }
    var source: Source
    /// Text after the keyword ("" with `.clipboard`: the caller reads the pasteboard).
    var text: String

    func engine(for preference: SpellCheckEngine) -> SpellCheckEngine {
        source == .clipboard && preference == .naver ? .local : preference
    }

    static let keywords = ["맞춤법", "맞춤법검사", "맞춤법 검사"]

    /// "맞춤법 아버지가방에" → typed text, "맞춤법" alone → clipboard. "맞춤법검사기 사용법" or
    /// "맞춤법 검사기" stay ordinary searches (the keyword must be followed by a space or end the query).
    static func parse(_ trimmed: String) -> SpellCheckQuery? {
        let q = trimmed.precomposedStringWithCanonicalMapping
        // Longest keyword first so "맞춤법 검사 문장" uses "맞춤법 검사" rather than leaving "검사 문장".
        for kw in keywords.sorted(by: { $0.count > $1.count }) {
            guard q.hasPrefix(kw) else { continue }
            let rest = q.dropFirst(kw.count)
            if rest.isEmpty { return SpellCheckQuery(source: .clipboard, text: "") }
            guard let first = rest.first, first == " " || first == "\t" else { continue }
            let text = rest.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { return SpellCheckQuery(source: .clipboard, text: "") }
            // "맞춤법 검사기", "맞춤법 규정" … are more likely document searches than sentences to fix.
            if kw == "맞춤법", ["검사기", "검사"].contains(text) { return nil }
            return SpellCheckQuery(source: .typed, text: text)
        }
        return nil
    }
}

/// One fix the checker suggested.
struct SpellCorrection: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case spelling, spacing, standardWord, statistical, other

        var label: String {
            switch self {
            case .spelling: return "맞춤법"
            case .spacing: return "띄어쓰기"
            case .standardWord: return "표준어 의심"
            case .statistical: return "통계적 교정"
            case .other: return "교정"
            }
        }

        /// Naver colours each fix by type (`<em class='red_text'>`).
        init(naverClass: String) {
            switch naverClass {
            case "red_text": self = .spelling
            case "green_text": self = .spacing
            case "violet_text": self = .standardWord
            case "blue_text": self = .statistical
            default: self = .other
            }
        }
    }

    var original: String
    var corrected: String
    var kind: Kind
}

struct SpellCheckResult: Equatable, Sendable {
    var original: String
    var corrected: String
    var corrections: [SpellCorrection]
    var engine: SpellCheckEngine
    /// True when only the first `SpellCheckLimits.maxCharacters` characters were checked.
    var truncated: Bool = false

    var hasChanges: Bool { corrected != original || !corrections.isEmpty }
}

enum SpellCheckLimits {
    /// Naver's checker accepts up to 500 characters per request; the local checker uses the same cap.
    static let maxCharacters = 500
    /// Detail rows shown under the corrected sentence.
    static let maxCorrectionRows = 5
    /// Wait after the last keystroke before checking (the network engine never runs per keystroke).
    static let debounce: TimeInterval = 0.6
    static let timeout: TimeInterval = 5

    /// Cuts `text` to the limit at the last whitespace (so a word is never split). Returns (text, truncated).
    static func clamp(_ text: String) -> (String, Bool) {
        guard text.count > maxCharacters else { return (text, false) }
        let head = text.prefix(maxCharacters)
        if let cut = head.lastIndex(where: { $0 == " " || $0 == "\n" || $0 == "\t" }), cut > head.startIndex {
            return (String(head[..<cut]).trimmingCharacters(in: .whitespacesAndNewlines), true)
        }
        return (String(head), true)
    }
}

// MARK: - Naver response parsing

enum NaverSpellerError: LocalizedError, Equatable {
    case invalidKey
    case server(String)
    case unparsable
    case badStatus(Int)
    case keyNotFound

    var errorDescription: String? {
        switch self {
        case .invalidKey: return "네이버 검사 키가 만료되었습니다"
        case .server(let m): return "네이버 맞춤법 검사기 오류: \(m)"
        case .unparsable: return "네이버 맞춤법 검사기 응답을 읽지 못했습니다"
        case .badStatus(let c): return "네이버 맞춤법 검사기 응답 오류 (HTTP \(c))"
        case .keyNotFound: return "네이버 맞춤법 검사기 키를 찾지 못했습니다 (페이지 구조가 바뀌었을 수 있음)"
        }
    }
}

enum NaverSpellerParser {
    /// The search results page embeds `SpellerProxy?passportKey=<hex>`; the speller endpoint needs that key.
    static func passportKey(inSearchPage html: String) -> String? {
        guard let r = html.range(of: #"passportKey=([0-9a-fA-F]{16,64})"#, options: .regularExpression) else { return nil }
        return String(html[r].dropFirst("passportKey=".count))
    }

    /// Parses `{"message":{"result":{…}}}` (or the JSONP form `cb({...});`).
    static func parse(_ data: Data, original: String) throws -> SpellCheckResult {
        guard var body = String(data: data, encoding: .utf8) else { throw NaverSpellerError.unparsable }
        body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !body.hasPrefix("{"), let open = body.firstIndex(of: "("), let close = body.lastIndex(of: ")"), open < close {
            body = String(body[body.index(after: open)..<close])
        }
        guard let json = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any],
              let message = json["message"] as? [String: Any] else { throw NaverSpellerError.unparsable }
        if let error = message["error"] as? String {
            if error.contains("유효한 키") { throw NaverSpellerError.invalidKey }
            throw NaverSpellerError.server(error)
        }
        guard let result = message["result"] as? [String: Any],
              let notag = result["notag_html"] as? String else { throw NaverSpellerError.unparsable }

        let corrected = decodeEntities(notag.replacingOccurrences(of: "<br>", with: "\n"))
        let originals = spans(in: result["origin_html"] as? String ?? "", tag: "span")
        let fixes = spans(in: result["html"] as? String ?? "", tag: "em")
        var corrections: [SpellCorrection] = []
        // Naver underlines each error in origin_html and wraps its fix in html, in the same order.
        if originals.count == fixes.count {
            for (o, f) in zip(originals, fixes) where o.text != f.text {
                corrections.append(SpellCorrection(original: o.text, corrected: f.text, kind: .init(naverClass: f.cls)))
            }
        }
        return SpellCheckResult(original: original, corrected: corrected, corrections: corrections, engine: .naver)
    }

    /// `<tag class='x'>text</tag>` occurrences in order (inner tags removed, entities decoded).
    static func spans(in html: String, tag: String) -> [(cls: String, text: String)] {
        let pattern = "<\(tag)\\s+class=['\"]([^'\"]*)['\"]\\s*>(.*?)</\(tag)>"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else { return [] }
        let ns = html as NSString
        return re.matches(in: html, range: NSRange(location: 0, length: ns.length)).map { m in
            let cls = ns.substring(with: m.range(at: 1))
            var inner = ns.substring(with: m.range(at: 2)).replacingOccurrences(of: "<br>", with: "\n")
            inner = inner.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            return (cls, decodeEntities(inner))
        }
    }

    static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "&", let semi = s[i...].prefix(10).firstIndex(of: ";") {
                let name = String(s[s.index(after: i)..<semi])
                var rep: String?
                switch name {
                case "lt": rep = "<"
                case "gt": rep = ">"
                case "quot": rep = "\""
                case "amp": rep = "&"
                case "apos", "#39": rep = "'"
                case "nbsp": rep = " "
                default:
                    if name.hasPrefix("#x") || name.hasPrefix("#X"), let v = UInt32(name.dropFirst(2), radix: 16), let u = Unicode.Scalar(v) {
                        rep = String(Character(u))
                    } else if name.hasPrefix("#"), let v = UInt32(name.dropFirst()), let u = Unicode.Scalar(v) {
                        rep = String(Character(u))
                    }
                }
                if let rep {
                    out += rep
                    i = s.index(after: semi)
                    continue
                }
            }
            out.append(s[i])
            i = s.index(after: i)
        }
        return out
    }

    /// RFC 3986 unreserved characters stay; everything else (including `+`, `&`, `=`) is percent-encoded.
    static func percentEncode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics.intersection(CharacterSet(charactersIn: Unicode.Scalar(0)...Unicode.Scalar(127)))
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
}

// MARK: - Local (macOS) results

enum LocalSpellResultBuilder {
    /// Applies word fixes (NSString UTF-16 ranges from NSSpellChecker) to build the corrected sentence.
    /// Fixes without a suggestion are listed but leave the word unchanged.
    static func build(original: String, fixes: [(range: NSRange, suggestion: String?)]) -> SpellCheckResult {
        let ns = original as NSString
        let valid = fixes
            .filter { $0.range.location != NSNotFound && NSMaxRange($0.range) <= ns.length && $0.range.length > 0 }
            .sorted { $0.range.location < $1.range.location }
        var corrections: [SpellCorrection] = []
        let mutable = NSMutableString(string: original)
        var lastStart = Int.max
        for fix in valid.reversed() where NSMaxRange(fix.range) <= lastStart {
            let word = ns.substring(with: fix.range)
            if let s = fix.suggestion, !s.isEmpty, s != word {
                mutable.replaceCharacters(in: fix.range, with: s)
            }
            corrections.insert(SpellCorrection(original: word, corrected: fix.suggestion ?? "", kind: .spelling), at: 0)
            lastStart = fix.range.location
        }
        return SpellCheckResult(original: original, corrected: mutable as String, corrections: corrections, engine: .local)
    }
}

// MARK: - Launcher rows

/// Rows are shown as 「맞춤법」 rows (`InstantItemDTO.tool`): `value` is the big text that ↩ copies,
/// `label` is the grey detail next to it.
struct SpellCheckRow: Equatable, Sendable {
    var label: String
    var value: String
}

enum SpellCheckRows {
    /// Name of the checker in row details.
    static func checkerName(_ engine: SpellCheckEngine) -> String {
        engine == .local ? "Mac 맞춤법" : engine.shortName
    }

    /// First row: the whole corrected text (or the unchanged text with 「고칠 곳이 없어요」). Then one row per
    /// fix, skipping any fix whose text is the same as the first row (e.g. a one-word sentence where the
    /// only fix is the spacing of the whole text), so ↩ never shows the same sentence twice.
    static func make(_ r: SpellCheckResult, fromClipboard: Bool) -> [SpellCheckRow] {
        let source = fromClipboard ? "클립보드 글 · " : ""
        let cut = r.truncated ? " · 앞 \(SpellCheckLimits.maxCharacters)자만" : ""
        let checker = checkerName(r.engine)
        guard r.hasChanges else {
            let note = r.engine == .local ? " (띄어쓰기·문법은 안 봐요)" : ""
            return [SpellCheckRow(label: "고칠 곳이 없어요 · \(source)\(checker)\(note)\(cut)", value: r.original)]
        }
        let fixed = r.corrections.filter { !$0.corrected.isEmpty }
        let noSuggestion = r.corrections.count - fixed.count
        let summary: String
        if fixed.isEmpty && noSuggestion > 0 {
            summary = "틀린 곳 \(noSuggestion) · 추천 없음"
        } else if fixed.isEmpty {
            summary = "고침"
        } else {
            let kinds = Set(fixed.map(\.kind))
            let kindText = kinds.count == 1 ? "\(kinds.first!.label) " : ""
            summary = "\(kindText)\(fixed.count)곳 고침" + (noSuggestion > 0 ? " · 추천 없는 곳 \(noSuggestion)" : "")
        }
        var rows = [SpellCheckRow(label: "\(source)\(checker) · \(summary)\(cut)", value: r.corrected)]
        for c in r.corrections.prefix(SpellCheckLimits.maxCorrectionRows) {
            let fix = c.corrected.isEmpty ? "추천 없음" : c.corrected
            let row = SpellCheckRow(label: "\(c.original) → \(fix) · \(c.kind.label)", value: c.corrected.isEmpty ? c.original : c.corrected)
            if row.value == r.corrected || rows.contains(where: { $0.value == row.value }) { continue }
            rows.append(row)
        }
        return rows
    }
}
