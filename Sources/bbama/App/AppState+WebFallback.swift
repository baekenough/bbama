import Foundation

extension AppState {
    /// Adds Alfred-style fallback web searches to the launcher rows (see `WebSearchFallback.apply`).
    func withWebFallbackRows(_ rows: [LauncherRow], for trimmed: String) -> [LauncherRow] {
        WebSearchFallback.apply(
            to: rows, query: trimmed,
            keywords: settingsStore.settings.webSearchKeywords,
            settings: settingsStore.settings.webSearchFallback,
            hasFilters: !activeSearchFilters.isEmpty
        )
    }

    /// ⌘`number` opens the matching fallback web search. Returns false when there is none (the key passes through).
    @discardableResult
    func openWebFallback(number: Int) -> Bool {
        guard let index = WebSearchFallback.rowIndex(forNumber: number, in: rows) else { return false }
        selectedIndex = index
        activateSelected()
        return true
    }
}
