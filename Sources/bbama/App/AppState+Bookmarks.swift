import AppKit

extension AppState {
    /// Adds browser bookmark rows (and history, when turned on).
    /// - `bm <text>` / `북마크 <text>` (or `bm` alone) shows only bookmarks.
    /// - Otherwise up to 3 strong matches are mixed in below the top local results.
    /// Never waits for file I/O: the first query after launch may come back before bookmarks are loaded,
    /// and the current query re-runs when they are.
    func withBookmarkRows(_ rows: [LauncherRow], for trimmed: String) -> [LauncherRow] {
        let settings = settingsStore.settings.browserBookmarks
        guard settings.enabled else { return rows }
        let onlyText = BookmarkQuery.bookmarkOnlyText(trimmed)
        guard onlyText != nil || trimmed.count >= 2 else { return rows }

        let entries = BrowserBookmarkLibrary.shared.entries(settings: settings) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                let current = self.query.trimmingCharacters(in: .whitespacesAndNewlines)
                if current == trimmed { self.onQueryChanged(self.query) }
            }
        }
        if let onlyText {
            return BookmarkMatcher.search(onlyText, in: entries, limit: 30).map { .bookmark($0) }
        }

        let matches = BookmarkMatcher.search(trimmed, in: entries, limit: BookmarkRowPlacement.mixedLimit,
                                             minScore: BookmarkRowPlacement.mixedMinScore)
        guard !matches.isEmpty else { return rows }
        let index = BookmarkRowPlacement.insertionIndex(in: rows)
        var out = rows
        out.insert(contentsOf: matches.map { LauncherRow.bookmark($0) }, at: index)
        return out
    }

    /// ↩ opens the bookmark in an already-running browser: the browser it came from when that is
    /// running, else the running default browser, else another running browser, and only then
    /// launches the default browser (`WebPageOpener`). ⌘↩ always opens it in the default browser.
    func openBookmark(_ bookmark: BrowserBookmark, inDefaultBrowser: Bool) {
        guard BrowserBookmark.isOpenable(bookmark.url), let url = URL(string: bookmark.url) else {
            aiStatusText = "주소를 열 수 없습니다"
            return
        }
        let opened: Bool
        if inDefaultBrowser {
            opened = NSWorkspace.shared.open(url)
        } else {
            let source = BrowserBookmarkLibrary.shared.sourceInfos().first { $0.id == bookmark.sourceID }?.source
            var sourceID = source?.bundleID
            if sourceID == nil, let source, let appURL = BookmarkBrowserApp.url(for: source) {
                sourceID = Bundle(url: appURL)?.bundleIdentifier
            }
            opened = WebPageOpener.open(url, preferredBundleID: sourceID)
        }
        if !opened {
            aiStatusText = "주소를 열 수 없습니다"
            return
        }
        addLog(bookmark.origin == .history ? "방문 기록 열기" : "북마크 열기")
        onRequestHideLauncher?()
    }

    /// ⌘C on a bookmark row copies its URL. Returns false when the selected row isn't a bookmark.
    func copySelectedBookmarkURL() -> Bool {
        guard rows.indices.contains(selectedIndex), case .bookmark(let bookmark) = rows[selectedIndex] else { return false }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(bookmark.url, forType: .string)
        aiStatusText = "주소 복사됨: \(bookmark.displayHost)"
        return true
    }
}

enum BookmarkRowPlacement {
    static let mixedLimit = 3
    /// Title match (contains or better), host match, or choseong prefix — URL-only and folder-only matches
    /// are left to the `bm` prefix so ordinary searches stay focused on documents.
    static let mixedMinScore: Double = 35

    /// Below explicit AI results, the web-search row and the first two local results, and above the AI
    /// trigger row, so Enter keeps opening the same top result as before.
    static func insertionIndex(in rows: [LauncherRow]) -> Int {
        var index = 0
        while index < rows.count {
            if case .aiDocument = rows[index] { index += 1; continue }
            if case .webSearch = rows[index] { index += 1; continue }
            break
        }
        var localSeen = 0
        while index < rows.count, localSeen < 2 {
            if case .aiTrigger = rows[index] { break }
            index += 1
            localSeen += 1
        }
        return index
    }
}

enum BookmarkBrowserApp {
    /// The app that owns a bookmark source: known bundle id first, then an app named like the data folder.
    @MainActor
    static func url(for source: BrowserSource) -> URL? {
        if let id = source.bundleID, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            return url
        }
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        for dir in ["/Applications", (home as NSString).appendingPathComponent("Applications")] {
            let path = (dir as NSString).appendingPathComponent("\(source.appNameHint).app")
            if fm.fileExists(atPath: path) { return URL(fileURLWithPath: path) }
        }
        return nil
    }
}
