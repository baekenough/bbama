import AppKit

extension AppState {
    /// Count rows for `글자수 <text>` / `wc <text>`, or for the clipboard text when only the keyword is typed.
    /// nil when the query is not a count request, so the normal results are shown.
    func charCountRows() -> [LauncherRow]? {
        guard let parsed = CharCountQuery.parse(query) else { return nil }
        let rows: [(expression: String, result: String)]
        switch parsed {
        case .text(let text):
            rows = CharCountStats(text).rows(source: nil)
        case .clipboard:
            // Read only now (the keyword was typed), never in the background.
            if let text = SystemClipboardPasteboard().readCapture().text, !text.isEmpty {
                rows = CharCountClipboardCache.stats(for: text, changeCount: NSPasteboard.general.changeCount)
                    .rows(source: "클립보드 텍스트")
            } else {
                rows = [(expression: "클립보드에 텍스트가 없어요 · 「글자수 텍스트」처럼 입력하세요", result: "0")]
            }
        }
        return rows.enumerated().map { index, row in
            .instant(.tool(kind: .charCount, expression: row.expression, result: row.result, score: 2000 - Double(index) * 0.01))
        }
    }
}

/// Counting a large clipboard on every keystroke is wasteful; reuse the result until the clipboard changes.
@MainActor
enum CharCountClipboardCache {
    private static var cached: (changeCount: Int, stats: CharCountStats)?

    static func stats(for text: String, changeCount: Int) -> CharCountStats {
        if let cached, cached.changeCount == changeCount { return cached.stats }
        let stats = CharCountStats(text)
        cached = (changeCount, stats)
        return stats
    }
}
