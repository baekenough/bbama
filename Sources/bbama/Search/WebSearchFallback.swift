import AppKit
import Foundation

/// Alfred-style fallback web searches: when the launcher has nothing for a query, offer
/// 「네이버에서 '…' 검색」, 「구글에서 '…' 검색」, … built from the web search keywords.
struct WebSearchFallbackSettings: Codable, Equatable, Sendable {
    /// Show the web searches when nothing local matched.
    var enabled = true
    /// Also list them at the bottom when there are local results.
    var showWithResults = false

    init(enabled: Bool = true, showWithResults: Bool = false) {
        self.enabled = enabled
        self.showWithResults = showWithResults
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
        showWithResults = (try? c.decodeIfPresent(Bool.self, forKey: .showWithResults)) ?? false
    }
}

enum WebSearchFallback {
    /// ⌘1…⌘9.
    static let maxRows = 9

    /// Queries that belong to another launcher mode (`;스니펫`, `:이모지`, `~/폴더`, `/경로`) never get web rows.
    static func isEligible(_ query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return false }
        guard !";:~/".contains(first) else { return false }
        return !hasExtensionFilter(trimmed)
    }

    // The core does not include extension-only filters in its date/folder chip list.
    static func hasExtensionFilter(_ trimmed: String) -> Bool {
        trimmed.split(whereSeparator: \.isWhitespace).contains { word in
            let token = word.lowercased()
            guard token.hasPrefix(".") || token.hasPrefix("ext:") else { return false }
            let ext = token.dropFirst(token.hasPrefix(".") ? 1 : 4)
            return (1...10).contains(ext.utf8.count) && ext.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
                && ext.contains(where: \.isLetter)
        }
    }

    /// Fallback rows for `query`, in settings order: enabled, valid, 「결과 없을 때 보여주기」 on,
    /// duplicate keywords skipped (the first one wins, like keyword search). `fallbackRank` is 1-based (⌘N).
    static func matches(for query: String, keywords: [WebSearchKeyword]) -> [WebSearchMatch] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        var seen = Set<String>()
        var result: [WebSearchMatch] = []
        for entry in keywords where entry.enabled && entry.ownValidationIssue == nil {
            guard seen.insert(entry.normalizedKeyword).inserted, entry.showInFallback,
                  let url = entry.searchURL(for: text) else { continue }
            result.append(WebSearchMatch(
                keyword: entry.normalizedKeyword, name: entry.displayName, text: text, url: url,
                fallbackRank: result.count + 1
            ))
            if result.count == maxRows { break }
        }
        return result
    }

    /// Adds the fallback rows: on top when nothing local matched (the AI row stays right below them),
    /// at the bottom when there are results and 「결과가 있어도 보여주기」 is on.
    static func apply(
        to rows: [LauncherRow], query: String, keywords: [WebSearchKeyword],
        settings: WebSearchFallbackSettings, hasFilters: Bool
    ) -> [LauncherRow] {
        guard settings.enabled, !hasFilters, isEligible(query) else { return rows }
        // "n 견적서" already offers its own web search.
        if rows.contains(where: { if case .webSearch = $0 { return true } else { return false } }) { return rows }
        let web = matches(for: query, keywords: keywords).map { LauncherRow.webSearch($0) }
        guard !web.isEmpty else { return rows }
        let hasResults = rows.contains { if case .aiTrigger = $0 { return false } else { return true } }
        if !hasResults { return web + rows }
        return settings.showWithResults ? rows + web : rows
    }

    /// Row index for ⌘`number` (1…9), or nil when there is no such fallback row.
    static func rowIndex(forNumber number: Int, in rows: [LauncherRow]) -> Int? {
        rows.firstIndex {
            if case .webSearch(let match) = $0 { return match.fallbackRank == number }
            return false
        }
    }

    /// ⌘1…⌘9 (no other modifiers) → 1…9.
    static func shortcutNumber(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Int? {
        guard flags.intersection([.command, .shift, .option, .control]) == .command else { return nil }
        return digitKeyCodes[keyCode]
    }

    private static let digitKeyCodes: [UInt16: Int] = [18: 1, 19: 2, 20: 3, 21: 4, 23: 5, 22: 6, 26: 7, 28: 8, 25: 9]

    /// `search.naver.com` → `naver.com`, `www.google.com` → `google.com`.
    static func displayDomain(_ url: URL) -> String {
        var host = url.host?.lowercased() ?? ""
        for prefix in ["www.", "search.", "m."] where host.hasPrefix(prefix) && host.split(separator: ".").count > 2 {
            host.removeFirst(prefix.count)
        }
        return host
    }
}
