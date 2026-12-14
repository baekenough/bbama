import Foundation

/// Alfred-style web search keyword: typing "<keyword> <text>" in the launcher offers to search <text> on the web.
struct WebSearchKeyword: Codable, Equatable, Hashable, Identifiable, Sendable {
    var id: UUID = UUID()
    var keyword: String
    var name: String
    /// URL with a `{query}` placeholder, e.g. "https://www.google.com/search?q={query}".
    var urlTemplate: String
    var enabled: Bool = true
    /// Offer this search when the launcher finds nothing (Alfred-style fallback).
    var showInFallback: Bool = true

    static let placeholder = "{query}"

    static let defaults: [WebSearchKeyword] = [
        WebSearchKeyword(keyword: "n", name: "네이버", urlTemplate: "https://search.naver.com/search.naver?query={query}"),
        WebSearchKeyword(keyword: "g", name: "구글", urlTemplate: "https://www.google.com/search?q={query}"),
        WebSearchKeyword(keyword: "y", name: "유튜브", urlTemplate: "https://www.youtube.com/results?search_query={query}")
    ]

    init(id: UUID = UUID(), keyword: String, name: String, urlTemplate: String, enabled: Bool = true,
         showInFallback: Bool = true) {
        self.id = id
        self.keyword = keyword
        self.name = name
        self.urlTemplate = urlTemplate
        self.enabled = enabled
        self.showInFallback = showInFallback
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        keyword = (try? c.decodeIfPresent(String.self, forKey: .keyword)) ?? ""
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        urlTemplate = (try? c.decodeIfPresent(String.self, forKey: .urlTemplate)) ?? ""
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
        showInFallback = (try? c.decodeIfPresent(Bool.self, forKey: .showInFallback)) ?? true
    }

    var normalizedKeyword: String {
        keyword.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? normalizedKeyword : trimmed
    }

    /// Problem with this entry on its own, or nil when it is usable.
    var ownValidationIssue: String? {
        let kw = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        if kw.isEmpty { return "키워드를 입력하세요" }
        if kw.rangeOfCharacter(from: .whitespacesAndNewlines) != nil { return "키워드에 공백을 넣을 수 없습니다" }
        let template = urlTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        if !template.contains(Self.placeholder) { return "URL에 {query}가 있어야 합니다" }
        guard let probe = URL(string: template.replacingOccurrences(of: Self.placeholder, with: "test")),
              let scheme = probe.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = probe.host, !host.isEmpty else {
            return "http:// 또는 https:// 로 시작하는 올바른 URL이어야 합니다"
        }
        return nil
    }

    /// Builds the search URL for `text`, percent-encoding everything outside RFC 3986 unreserved characters
    /// (so Korean, spaces, &, #, +, ?, = and / in the query cannot break the URL).
    func searchURL(for text: String) -> URL? {
        guard ownValidationIssue == nil,
              let encoded = text.addingPercentEncoding(withAllowedCharacters: Self.queryValueAllowed) else { return nil }
        let template = urlTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        return URL(string: template.replacingOccurrences(of: Self.placeholder, with: encoded))
    }

    /// ASCII letters, digits and "-._~" only. (CharacterSet.alphanumerics would also allow Hangul.)
    static let queryValueAllowed: CharacterSet = {
        var set = CharacterSet()
        set.insert(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return set
    }()
}

/// A launcher query that matched a web search keyword.
struct WebSearchMatch: Equatable, Sendable {
    let keyword: String
    let name: String
    let text: String
    let url: URL
    /// 1-based position among the fallback web searches (⌘1…⌘9); nil for a typed "<keyword> <text>" search.
    var fallbackRank: Int? = nil
}

enum WebSearchMatcher {
    /// Per-entry validation for the settings list, including duplicate keywords (the first one wins).
    static func validationIssues(for keywords: [WebSearchKeyword]) -> [UUID: String] {
        var issues: [UUID: String] = [:]
        var seen = Set<String>()
        for entry in keywords {
            if let issue = entry.ownValidationIssue {
                issues[entry.id] = issue
                continue
            }
            let kw = entry.normalizedKeyword
            if seen.contains(kw) {
                issues[entry.id] = "'\(kw)' 키워드가 중복됩니다 (위쪽 항목이 사용됩니다)"
            } else {
                seen.insert(kw)
            }
        }
        return issues
    }

    /// Matches "<keyword> <text>": keyword is case-insensitive, separated by whitespace, and text must be non-empty.
    /// Disabled or invalid entries are skipped; with duplicate keywords the first valid entry wins.
    static func match(query: String, keywords: [WebSearchKeyword]) -> WebSearchMatch? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let separator = trimmed.firstIndex(where: { $0.isWhitespace }) else { return nil }
        let typedKeyword = trimmed[..<separator].lowercased()
        let text = trimmed[separator...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typedKeyword.isEmpty, !text.isEmpty else { return nil }

        for entry in keywords where entry.enabled && entry.normalizedKeyword == typedKeyword {
            if let url = entry.searchURL(for: text) {
                return WebSearchMatch(keyword: entry.normalizedKeyword, name: entry.displayName, text: text, url: url)
            }
        }
        return nil
    }
}
