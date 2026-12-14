import Foundation

/// `글자수 <text>` / `wc <text>`: character, byte, word and line counts shown as calculator rows
/// (Enter copies the number). A bare `글자수` / `wc` counts the clipboard text instead.
enum CharCountQuery: Equatable, Sendable {
    /// Count the text typed after the keyword.
    case text(String)
    /// Keyword only: count whatever text is on the clipboard.
    case clipboard

    static let keywords = ["글자수", "wc"]

    /// `rawQuery` is the launcher text as typed (not trimmed), so trailing spaces inside the text still count.
    static func parse(_ rawQuery: String) -> CharCountQuery? {
        var q = Substring(rawQuery)
        while let first = q.first, first.isWhitespace { q = q.dropFirst() }
        for keyword in keywords {
            guard q.lowercased().hasPrefix(keyword) else { continue }
            let rest = q.dropFirst(keyword.count)
            if rest.allSatisfy(\.isWhitespace) { return .clipboard }
            // The keyword must be a whole word: "wcag" or "글자수세기" is a normal search.
            guard let sep = rest.first, sep.isWhitespace else { return nil }
            return .text(String(rest.dropFirst()))
        }
        return nil
    }
}

struct CharCountStats: Equatable, Sendable {
    /// Characters as people count them: one per grapheme cluster (an emoji or 한 = 1), line breaks included.
    var withSpaces: Int
    var withoutSpaces: Int
    var utf8Bytes: Int
    /// KS X 1001 (완성형/EUC-KR) convention used by Korean forms and SMS limits:
    /// ASCII is 1 byte, everything else (한글, 한자, 기호, emoji) 2 bytes per character.
    var eucKRBytes: Int
    var words: Int
    var lines: Int

    init(_ raw: String) {
        // macOS file names and some apps hand out decomposed Hangul (NFD); count it like typed text.
        let text = raw.precomposedStringWithCanonicalMapping
        var withSpaces = 0, withoutSpaces = 0, euc = 0
        for ch in text {
            withSpaces += 1
            if !ch.isWhitespace { withoutSpaces += 1 }
            euc += ch.unicodeScalars.allSatisfy(\.isASCII) ? ch.utf8.count : 2
        }
        self.withSpaces = withSpaces
        self.withoutSpaces = withoutSpaces
        self.utf8Bytes = text.utf8.count
        self.eucKRBytes = euc
        self.words = text.split(whereSeparator: \.isWhitespace).count
        if text.isEmpty {
            self.lines = 0
        } else {
            let pieces = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
            self.lines = (text.last?.isNewline ?? false) ? pieces - 1 : pieces
        }
    }

    /// (expression, result) pairs for calculator rows. `source` prefixes the label (e.g. "클립보드 텍스트").
    func rows(source: String?) -> [(expression: String, result: String)] {
        let p = source.map { "\($0) · " } ?? ""
        var out: [(String, String)] = [
            ("\(p)공백 포함 (자)", Self.grouped(withSpaces)),
            ("\(p)공백 제외 (자)", Self.grouped(withoutSpaces)),
            ("\(p)바이트 (UTF-8)", Self.grouped(utf8Bytes)),
            ("\(p)바이트 (한글 2·영문 1, 문자 단문 90바이트 기준)", Self.grouped(eucKRBytes)),
            ("\(p)단어", Self.grouped(words)),
        ]
        if lines > 1 { out.append(("\(p)줄", Self.grouped(lines))) }
        return out.map { (expression: $0.0, result: $0.1) }
    }

    static func grouped(_ n: Int) -> String {
        let digits = String(n.magnitude)
        var out = ""
        for (i, ch) in digits.enumerated() {
            if i > 0 && (digits.count - i) % 3 == 0 { out.append(",") }
            out.append(ch)
        }
        return n < 0 ? "-" + out : out
    }
}
