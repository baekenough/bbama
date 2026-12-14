import Foundation
import SQLite3

// Browser bookmarks (and opt-in history) for the launcher.
//
// Everything here only *reads* browser files: Chromium `Bookmarks` JSON, Safari `Bookmarks.plist`
// and, when the user turns it on, a temporary copy of Chromium's `History` SQLite database
// (the live file is locked by the browser and is never opened directly). Nothing leaves the Mac.

// MARK: - Settings

struct BrowserBookmarkSettings: Codable, Equatable, Sendable {
    /// Show matching bookmarks in launcher results.
    var enabled: Bool = true
    /// Also search browsing history (Chromium-family browsers only). Off by default.
    var includeHistory: Bool = false
    /// `BrowserSource.id`s the user switched off.
    var disabledSourceIDs: [String] = []

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = BrowserBookmarkSettings()
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? d.enabled
        includeHistory = (try? c.decodeIfPresent(Bool.self, forKey: .includeHistory)) ?? d.includeHistory
        disabledSourceIDs = (try? c.decodeIfPresent([String].self, forKey: .disabledSourceIDs)) ?? d.disabledSourceIDs
    }

    func isSourceEnabled(_ id: String) -> Bool { !disabledSourceIDs.contains(id) }
}

// MARK: - Sources

struct BrowserSource: Hashable, Sendable, Identifiable {
    enum Kind: String, Sendable { case chromium, safari }

    let kind: Kind
    /// Browser name shown to the user ("Chrome", "웨일", or the folder name for other Chromium apps).
    let browserName: String
    /// Profile folder name ("Default", "Profile 1"); empty for Safari.
    let profileDir: String
    /// Profile name from Chromium's `Local State` (e.g. "업무"), when available.
    let profileLabel: String?
    let bundleID: String?
    /// App name to look for in /Applications when there is no known bundle id.
    let appNameHint: String
    /// Folder holding the `Bookmarks` / `History` files.
    let directory: String

    var id: String { "\(kind.rawValue):\(directory)" }

    var bookmarksPath: String {
        kind == .safari ? (directory as NSString).appendingPathComponent("Bookmarks.plist")
            : (directory as NSString).appendingPathComponent("Bookmarks")
    }

    var historyPath: String? {
        kind == .chromium ? (directory as NSString).appendingPathComponent("History") : nil
    }

    var displayName: String {
        guard kind == .chromium else { return browserName }
        let profile: String
        if let label = profileLabel, !label.isEmpty {
            profile = label
        } else if profileDir == "Default" {
            profile = "기본 프로필"
        } else {
            profile = profileDir
        }
        return "\(browserName) · \(profile)"
    }
}

enum BrowserSourceDiscovery {
    struct Known: Sendable {
        let relativeDir: String
        let name: String
        let bundleID: String
    }

    /// Chromium-family browsers with a known data folder (relative to ~/Library/Application Support).
    static let knownChromium: [Known] = [
        Known(relativeDir: "Google/Chrome", name: "Chrome", bundleID: "com.google.Chrome"),
        Known(relativeDir: "Google/Chrome Beta", name: "Chrome Beta", bundleID: "com.google.Chrome.beta"),
        Known(relativeDir: "Google/Chrome Dev", name: "Chrome Dev", bundleID: "com.google.Chrome.dev"),
        Known(relativeDir: "Google/Chrome Canary", name: "Chrome Canary", bundleID: "com.google.Chrome.canary"),
        Known(relativeDir: "BraveSoftware/Brave-Browser", name: "Brave", bundleID: "com.brave.Browser"),
        Known(relativeDir: "Microsoft Edge", name: "Edge", bundleID: "com.microsoft.edgemac"),
        Known(relativeDir: "Arc/User Data", name: "Arc", bundleID: "company.thebrowser.Browser"),
        Known(relativeDir: "Naver/Whale", name: "웨일", bundleID: "com.naver.Whale"),
        Known(relativeDir: "Vivaldi", name: "Vivaldi", bundleID: "com.vivaldi.Vivaldi"),
        Known(relativeDir: "Chromium", name: "Chromium", bundleID: "org.chromium.Chromium"),
    ]

    /// Finds every browser profile that has a bookmarks file.
    /// `appSupport` = ~/Library/Application Support, `safariDir` = ~/Library/Safari (injectable for tests).
    static func discover(appSupport: String, safariDir: String?, fileManager fm: FileManager = .default) -> [BrowserSource] {
        var out: [BrowserSource] = []
        var seenDirs = Set<String>()

        func addChromium(root: String, name: String, bundleID: String?, hint: String, requireBookmarks: Bool) {
            let labels = profileLabels(localStatePath: (root as NSString).appendingPathComponent("Local State"))
            for profile in profileDirs(in: root, fileManager: fm) {
                let dir = (root as NSString).appendingPathComponent(profile)
                let std = (dir as NSString).standardizingPath
                let hasBookmarks = fm.fileExists(atPath: (dir as NSString).appendingPathComponent("Bookmarks"))
                let hasHistory = fm.fileExists(atPath: (dir as NSString).appendingPathComponent("History"))
                // Unknown apps need a Bookmarks file: Electron apps (Slack, Codex, …) also keep
                // a `Local State` and a `History` database but are not browsers.
                guard !seenDirs.contains(std), hasBookmarks || (hasHistory && !requireBookmarks) else { continue }
                seenDirs.insert(std)
                out.append(BrowserSource(kind: .chromium, browserName: name, profileDir: profile,
                                         profileLabel: labels[profile], bundleID: bundleID,
                                         appNameHint: hint, directory: dir))
            }
        }

        var knownRoots = Set<String>()
        for known in knownChromium {
            let root = (appSupport as NSString).appendingPathComponent(known.relativeDir)
            knownRoots.insert((root as NSString).standardizingPath)
            addChromium(root: root, name: known.name, bundleID: known.bundleID,
                        hint: (known.relativeDir as NSString).lastPathComponent, requireBookmarks: false)
        }

        // Any other Chromium-based app: ~/Library/Application Support/<App>/<Profile>/Bookmarks
        // with a `Local State` file next to the profiles.
        let others = ((try? fm.contentsOfDirectory(atPath: appSupport)) ?? []).sorted()
        for name in others where !name.hasPrefix(".") {
            let root = (appSupport as NSString).appendingPathComponent(name)
            guard !knownRoots.contains((root as NSString).standardizingPath),
                  fm.fileExists(atPath: (root as NSString).appendingPathComponent("Local State"))
            else { continue }
            addChromium(root: root, name: name, bundleID: nil, hint: name, requireBookmarks: true)
        }

        if let safariDir {
            let plist = (safariDir as NSString).appendingPathComponent("Bookmarks.plist")
            // fileExists works without Full Disk Access; reading may still be denied (reported as a status).
            if fm.fileExists(atPath: plist) {
                out.append(BrowserSource(kind: .safari, browserName: "Safari", profileDir: "", profileLabel: nil,
                                         bundleID: "com.apple.Safari", appNameHint: "Safari", directory: safariDir))
            }
        }
        return out
    }

    /// "Default" first, then "Profile 1", "Profile 2", … (numeric order), plus Arc-style named profiles
    /// that contain a Bookmarks file.
    static func profileDirs(in root: String, fileManager fm: FileManager) -> [String] {
        guard let names = try? fm.contentsOfDirectory(atPath: root) else { return [] }
        let candidates = names.filter { name in
            if name == "Default" || name.hasPrefix("Profile ") { return true }
            if name.hasPrefix(".") || name == "System Profile" || name == "Guest Profile" { return false }
            return fm.fileExists(atPath: ((root as NSString).appendingPathComponent(name) as NSString)
                .appendingPathComponent("Bookmarks"))
        }
        func rank(_ s: String) -> (Int, Int, String) {
            if s == "Default" { return (0, 0, s) }
            if s.hasPrefix("Profile "), let n = Int(s.dropFirst("Profile ".count)) { return (1, n, s) }
            return (2, 0, s)
        }
        return candidates.sorted { rank($0) < rank($1) }
    }

    /// Profile folder -> user-visible name, from Chromium's `Local State` (`profile.info_cache.<dir>.name`).
    static func profileLabels(localStatePath: String) -> [String: String] {
        guard let data = FileManager.default.contents(atPath: localStatePath),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let profile = json["profile"] as? [String: Any],
              let cache = profile["info_cache"] as? [String: Any]
        else { return [:] }
        var out: [String: String] = [:]
        for (dir, value) in cache {
            if let info = value as? [String: Any], let name = info["name"] as? String, !name.isEmpty {
                out[dir] = name
            }
        }
        return out
    }
}

// MARK: - Entries

struct BrowserBookmark: Hashable, Sendable, Identifiable {
    enum Origin: String, Sendable { case bookmark, history }

    let title: String
    let url: String
    /// Folder path inside the browser's bookmarks ("북마크바 › 업무"); empty for history.
    let folderPath: String
    let origin: Origin
    let sourceID: String
    let browserName: String
    let visitCount: Int
    let lastVisit: Date?

    // Pre-normalized search keys (NFC, lower-cased).
    let keyTitle: String
    let keyURL: String
    let keyHost: String
    let keyFolder: String
    let keyChoseong: String

    init(title: String, url: String, folderPath: String, origin: Origin, sourceID: String,
         browserName: String, visitCount: Int = 0, lastVisit: Date? = nil) {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        self.title = cleanTitle
        self.url = url
        self.folderPath = folderPath.precomposedStringWithCanonicalMapping
        self.origin = origin
        self.sourceID = sourceID
        self.browserName = browserName
        self.visitCount = visitCount
        self.lastVisit = lastVisit
        self.keyTitle = cleanTitle.lowercased()
        self.keyURL = url.precomposedStringWithCanonicalMapping.lowercased()
        let host = URL(string: url)?.host?.lowercased() ?? ""
        self.keyHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        self.keyFolder = self.folderPath.lowercased()
        self.keyChoseong = BookmarkMatcher.choseong(of: self.keyTitle)
    }

    var id: String { "\(origin.rawValue)|\(sourceID)|\(folderPath)|\(url)|\(title)" }

    /// Host without "www." for the row's second line.
    var displayHost: String { keyHost.isEmpty ? url : keyHost }

    var displayTitle: String { title.isEmpty ? displayHost : title }

    /// URL scheme we are willing to open (javascript: bookmarklets and browser-internal pages are skipped).
    static func isOpenable(_ url: String) -> Bool {
        guard let parsed = URL(string: url), let scheme = parsed.scheme?.lowercased(),
              scheme == "https" || scheme == "http", let host = parsed.host, !host.isEmpty else { return false }
        return true
    }
}

// MARK: - Parsers

enum BrowserBookmarkParser {
    enum ParseError: Error, Equatable {
        case permissionDenied
        case unreadable
        case invalidFormat
    }

    /// Chromium `Bookmarks` JSON (roots.bookmark_bar / other / synced, nested folders).
    static func parseChromium(data: Data, source: BrowserSource) throws -> [BrowserBookmark] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let roots = json["roots"] as? [String: Any]
        else { throw ParseError.invalidFormat }
        var out: [BrowserBookmark] = []
        let order = ["bookmark_bar", "other", "synced"]
        let keys = order.filter { roots[$0] != nil } + roots.keys.filter { !order.contains($0) }.sorted()
        for key in keys {
            guard let root = roots[key] as? [String: Any] else { continue }
            let rootName = (root["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? defaultRootName(key)
            walkChromium(root, path: [rootName], source: source, into: &out)
        }
        return out
    }

    private static func defaultRootName(_ key: String) -> String {
        switch key {
        case "bookmark_bar": return "북마크바"
        case "other": return "기타 북마크"
        case "synced": return "모바일 북마크"
        default: return key
        }
    }

    private static func walkChromium(_ node: [String: Any], path: [String], source: BrowserSource,
                                     into out: inout [BrowserBookmark]) {
        guard let children = node["children"] as? [[String: Any]] else { return }
        for child in children {
            let type = child["type"] as? String
            if type == "url" {
                guard let url = child["url"] as? String, BrowserBookmark.isOpenable(url) else { continue }
                out.append(BrowserBookmark(title: child["name"] as? String ?? "", url: url,
                                           folderPath: path.joined(separator: " › "), origin: .bookmark,
                                           sourceID: source.id, browserName: source.browserName))
            } else if type == "folder" || child["children"] != nil {
                let name = (child["name"] as? String) ?? ""
                walkChromium(child, path: path + [name], source: source, into: &out)
            }
        }
    }

    /// Safari `Bookmarks.plist` (binary or XML plist).
    static func parseSafari(data: Data, source: BrowserSource) throws -> [BrowserBookmark] {
        guard let root = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        else { throw ParseError.invalidFormat }
        var out: [BrowserBookmark] = []
        walkSafari(root, path: [], isRoot: true, source: source, into: &out)
        return out
    }

    private static func safariFolderName(_ title: String) -> String {
        switch title {
        case "BookmarksBar": return "즐겨찾기 막대"
        case "BookmarksMenu": return "북마크 메뉴"
        case "com.apple.ReadingList": return "읽기 목록"
        default: return title
        }
    }

    private static func walkSafari(_ node: [String: Any], path: [String], isRoot: Bool, source: BrowserSource,
                                   into out: inout [BrowserBookmark]) {
        let type = node["WebBookmarkType"] as? String
        if type == "WebBookmarkTypeLeaf" {
            guard let url = node["URLString"] as? String, BrowserBookmark.isOpenable(url) else { return }
            let uri = node["URIDictionary"] as? [String: Any]
            let title = (uri?["title"] as? String) ?? (node["Title"] as? String) ?? ""
            out.append(BrowserBookmark(title: title, url: url, folderPath: path.joined(separator: " › "),
                                       origin: .bookmark, sourceID: source.id, browserName: source.browserName))
            return
        }
        guard let children = node["Children"] as? [[String: Any]] else { return }
        var nextPath = path
        if !isRoot, let title = node["Title"] as? String, !title.isEmpty {
            nextPath.append(safariFolderName(title))
        }
        for child in children {
            walkSafari(child, path: nextPath, isRoot: false, source: source, into: &out)
        }
    }

    /// Reads a file, mapping "Operation not permitted" (no Full Disk Access) to `.permissionDenied`.
    static func readFile(_ path: String) throws -> Data {
        do {
            return try Data(contentsOf: URL(fileURLWithPath: path), options: [.mappedIfSafe])
        } catch let error as CocoaError where error.code == .fileReadNoPermission {
            throw ParseError.permissionDenied
        } catch let error as NSError {
            if let posix = error.userInfo[NSUnderlyingErrorKey] as? NSError,
               posix.domain == NSPOSIXErrorDomain, posix.code == Int(EPERM) || posix.code == Int(EACCES) {
                throw ParseError.permissionDenied
            }
            throw ParseError.unreadable
        }
    }

    static func parse(source: BrowserSource) throws -> [BrowserBookmark] {
        let data = try readFile(source.bookmarksPath)
        switch source.kind {
        case .chromium: return try parseChromium(data: data, source: source)
        case .safari: return try parseSafari(data: data, source: source)
        }
    }
}

// MARK: - History (opt-in, Chromium only)

enum BrowserHistoryReader {
    /// Chromium stores visit times as microseconds since 1601-01-01 UTC.
    static func date(fromChromeTime t: Int64) -> Date? {
        guard t > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(t) / 1_000_000 - 11_644_473_600)
    }

    static func chromeTime(from date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 + 11_644_473_600) * 1_000_000)
    }

    /// Copies `History` (and its `-wal`/`-journal`, if present) to a private temp folder, reads up to
    /// `limit` most recently visited URLs read-only, and deletes the copy. The browser's file is never opened.
    static func read(source: BrowserSource, limit: Int = 3000, fileManager fm: FileManager = .default) throws -> [BrowserBookmark] {
        guard let historyPath = source.historyPath, fm.fileExists(atPath: historyPath) else { return [] }
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("bbama-history-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: tmpDir) }
        let copy = tmpDir.appendingPathComponent("History")
        do {
            try fm.copyItem(at: URL(fileURLWithPath: historyPath), to: copy)
        } catch let error as CocoaError where error.code == .fileReadNoPermission {
            throw BrowserBookmarkParser.ParseError.permissionDenied
        } catch {
            throw BrowserBookmarkParser.ParseError.unreadable
        }
        for suffix in ["-wal", "-journal"] {
            let side = historyPath + suffix
            if fm.fileExists(atPath: side) {
                try? fm.copyItem(at: URL(fileURLWithPath: side), to: tmpDir.appendingPathComponent("History" + suffix))
            }
        }
        return try readDatabase(at: copy.path, source: source, limit: limit)
    }

    static func readDatabase(at path: String, source: BrowserSource, limit: Int) throws -> [BrowserBookmark] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            throw BrowserBookmarkParser.ParseError.invalidFormat
        }
        defer { sqlite3_close(db) }
        let sql = """
            SELECT url, title, visit_count, last_visit_time FROM urls
            WHERE hidden = 0 AND visit_count > 0
            ORDER BY last_visit_time DESC LIMIT ?1
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw BrowserBookmarkParser.ParseError.invalidFormat
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(max(1, min(limit, 20_000))))
        var out: [BrowserBookmark] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let urlC = sqlite3_column_text(stmt, 0) else { continue }
            let url = String(cString: urlC)
            guard BrowserBookmark.isOpenable(url) else { continue }
            let title = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let visits = Int(sqlite3_column_int64(stmt, 2))
            let last = date(fromChromeTime: sqlite3_column_int64(stmt, 3))
            out.append(BrowserBookmark(title: title, url: url, folderPath: "", origin: .history,
                                       sourceID: source.id, browserName: source.browserName,
                                       visitCount: visits, lastVisit: last))
        }
        return out
    }
}

// MARK: - Query parsing & matching

enum BookmarkQuery {
    /// Prefixes that show only bookmarks. "bm" alone lists bookmarks; "북마크" needs text after it so a plain
    /// search for the word 북마크 still finds documents.
    static func bookmarkOnlyText(_ query: String) -> String? {
        let q = query.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.caseInsensitiveCompare("bm") == .orderedSame { return "" }
        for keyword in ["bm", "북마크"] {
            guard q.count > keyword.count else { continue }
            let head = String(q.prefix(keyword.count))
            guard head.caseInsensitiveCompare(keyword) == .orderedSame else { continue }
            let rest = q.dropFirst(keyword.count)
            if let first = rest.first, first.isWhitespace {
                let text = rest.trimmingCharacters(in: .whitespacesAndNewlines)
                if keyword == "북마크" && text.isEmpty { return nil }
                return text
            }
        }
        return nil
    }
}

enum BookmarkMatcher {
    private static let initials: [Character] = Array("ㄱㄲㄴㄷㄸㄹㅁㅂㅃㅅㅆㅇㅈㅉㅊㅋㅌㅍㅎ")

    /// Hangul syllables -> initial consonants ("홈택스" -> "ㅎㅌㅅ"); other characters are kept.
    static func choseong(of text: String) -> String {
        var out = ""
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v >= 0xAC00 && v <= 0xD7A3 {
                out.append(initials[Int((v - 0xAC00) / 588)])
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    static func isChoseongOnly(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { (0x3131...0x314E).contains($0.value) }
    }

    /// Literal (byte-wise) substring test; keys and tokens are already NFC + lower-cased.
    @inline(__always)
    private static func has(_ haystack: String, _ needle: String) -> Bool {
        haystack.utf8.count >= needle.utf8.count && haystack.range(of: needle, options: .literal) != nil
    }

    /// Score for one token against one entry (0 = no match).
    static func tokenScore(_ token: String, _ e: BrowserBookmark) -> Double {
        var best = 0.0
        let title = e.keyTitle
        if title == token { best = 100 }
        else if title.hasPrefix(token) { best = 80 }
        else if let r = title.range(of: token, options: .literal) {
            // Start of a word inside the title ranks above a match in the middle of a word.
            let wordStart = r.lowerBound == title.startIndex || !title[title.index(before: r.lowerBound)].isLetter
            best = wordStart ? 60 : 40
        }
        if best >= 55 { return best }
        if token.utf8.count >= 2 {
            if e.keyHost.hasPrefix(token) { best = max(best, 55) }
            else if best < 35 && has(e.keyHost, token) { best = 35 }
            else if best < 20 && has(e.keyURL, token) { best = 20 }
            if best < 15 && has(e.keyFolder, token) { best = 15 }
        }
        if best < 45, token.count >= 2, isChoseongOnly(token) {
            if e.keyChoseong.hasPrefix(token) { best = max(best, 45) }
            else if has(e.keyChoseong, token) { best = max(best, 30) }
        }
        return best
    }

    /// Ranked matches. Every token must match; bookmarks rank slightly above history, and history is
    /// boosted by visit count and recency. The same URL appears once (bookmark preferred).
    static func search(_ query: String, in entries: [BrowserBookmark], limit: Int,
                       minScore: Double = 0, now: Date = Date()) -> [BrowserBookmark] {
        let tokens = query.precomposedStringWithCanonicalMapping.lowercased()
            .split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var scored: [(BrowserBookmark, Double)] = []
        if tokens.isEmpty {
            // "bm" alone: bookmarks in their own order, then most visited history.
            let bookmarks = entries.filter { $0.origin == .bookmark }
            let history = entries.filter { $0.origin == .history }.sorted { frecency($0, now: now) > frecency($1, now: now) }
            return dedupe(bookmarks + history, limit: limit)
        }
        for e in entries {
            var total = 0.0
            var minToken = Double.infinity
            for token in tokens {
                let s = tokenScore(token, e)
                if s == 0 { total = 0; minToken = 0; break }
                total += s
                minToken = min(minToken, s)
            }
            guard total > 0, minToken >= minScore else { continue }
            let boost = e.origin == .bookmark ? 10 : frecency(e, now: now)
            scored.append((e, total / Double(tokens.count) + boost))
        }
        scored.sort { a, b in
            if a.1 != b.1 { return a.1 > b.1 }
            if a.0.keyTitle.count != b.0.keyTitle.count { return a.0.keyTitle.count < b.0.keyTitle.count }
            return a.0.id < b.0.id
        }
        return dedupe(scored.map(\.0), limit: limit)
    }

    /// 0…~15 boost for history from visit count and how recently it was visited.
    static func frecency(_ e: BrowserBookmark, now: Date) -> Double {
        var boost = log(Double(max(0, e.visitCount)) + 1) * 2.5
        if let last = e.lastVisit {
            let days = max(0, now.timeIntervalSince(last) / 86_400)
            boost += days < 1 ? 5 : days < 7 ? 3 : days < 30 ? 1 : 0
        }
        return min(boost, 15)
    }

    static func normalizedURL(_ url: String) -> String {
        var u = url.lowercased()
        if let hash = u.firstIndex(of: "#") { u = String(u[..<hash]) }
        while u.hasSuffix("/") { u.removeLast() }
        for prefix in ["https://", "http://"] where u.hasPrefix(prefix) { u = String(u.dropFirst(prefix.count)) }
        if u.hasPrefix("www.") { u = String(u.dropFirst(4)) }
        return u
    }

    private static func dedupe(_ list: [BrowserBookmark], limit: Int) -> [BrowserBookmark] {
        var seen = Set<String>()
        var out: [BrowserBookmark] = []
        // Bookmarks win over history for the same URL even when history ranked higher.
        let bookmarkURLs = Set(list.filter { $0.origin == .bookmark }.map { normalizedURL($0.url) })
        for e in list {
            let key = normalizedURL(e.url)
            if e.origin == .history && bookmarkURLs.contains(key) { continue }
            guard seen.insert(key).inserted else { continue }
            out.append(e)
            if out.count >= limit { break }
        }
        return out
    }
}

// MARK: - Cached library

/// Loads and caches bookmarks per source, re-reading a file only when its modification date or size changes.
/// Loading happens on a background queue; `entries` never blocks on file I/O.
final class BrowserBookmarkLibrary: @unchecked Sendable {
    static let shared = BrowserBookmarkLibrary()

    enum SourceStatus: Equatable, Sendable {
        case notLoaded
        case ok(count: Int)
        case permissionDenied
        case failed
    }

    struct SourceInfo: Equatable, Sendable, Identifiable {
        let source: BrowserSource
        var bookmarks: SourceStatus
        var history: SourceStatus
        var id: String { source.id }
    }

    private struct FileStamp: Equatable { let mtime: Date; let size: Int }

    private struct Cached {
        var stamp: FileStamp?
        var entries: [BrowserBookmark]
        var status: SourceStatus
        var loadedAt: Date
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "bbama.bookmarks", qos: .utility)
    private let appSupport: String
    private let safariDir: String?
    private let fileManager: FileManager
    /// History changes on every page load, so it is re-read at most this often.
    private let historyRefreshInterval: TimeInterval
    /// File stamps are checked at most this often (they are cheap, but the launcher queries on every key).
    private let stampCheckInterval: TimeInterval

    private var sources: [BrowserSource] = []
    private var sourcesAt: Date?
    private var bookmarkCache: [String: Cached] = [:]
    private var historyCache: [String: Cached] = [:]
    private var lastStampCheck: Date?
    private var loading = false
    private var notifyEvenIfUnchanged = false
    /// Settings from the most recent call; a queued background reload always uses these, not the ones it was started with.
    private var latestSettings = BrowserBookmarkSettings()
    private var pendingCallbacks: [@Sendable () -> Void] = []

    init(appSupport: String? = nil, safariDir: String? = nil, fileManager: FileManager = .default,
         historyRefreshInterval: TimeInterval = 120, stampCheckInterval: TimeInterval = 2) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        self.appSupport = appSupport ?? (home as NSString).appendingPathComponent("Library/Application Support")
        self.safariDir = safariDir ?? (home as NSString).appendingPathComponent("Library/Safari")
        self.fileManager = fileManager
        self.historyRefreshInterval = historyRefreshInterval
        self.stampCheckInterval = stampCheckInterval
    }

    /// Entries for the enabled sources from the cache. If anything may be stale, starts a background
    /// refresh and calls `onUpdate` (on the main queue) when new entries are ready.
    func entries(settings: BrowserBookmarkSettings, now: Date = Date(),
                 onUpdate: (@Sendable () -> Void)? = nil) -> [BrowserBookmark] {
        lock.lock()
        let needsCheck = loading || settings != latestSettings
            || (lastStampCheck.map { now.timeIntervalSince($0) >= stampCheckInterval } ?? true)
        var out: [BrowserBookmark] = []
        for source in sources where settings.enabled && settings.isSourceEnabled(source.id) {
            out.append(contentsOf: bookmarkCache[source.id]?.entries ?? [])
            if settings.includeHistory { out.append(contentsOf: historyCache[source.id]?.entries ?? []) }
        }
        lock.unlock()
        if needsCheck { refresh(settings: settings, now: now, onUpdate: onUpdate) }
        return out
    }

    /// Per-source status for the settings screen.
    func sourceInfos() -> [SourceInfo] {
        lock.lock(); defer { lock.unlock() }
        return sources.map { s in
            SourceInfo(source: s,
                       bookmarks: bookmarkCache[s.id]?.status ?? .notLoaded,
                       history: historyCache[s.id]?.status ?? .notLoaded)
        }
    }

    /// Starts a background refresh (discovery + changed files). `completion` runs on the main queue
    /// only if something changed (or always, with `alwaysNotify`).
    func refresh(settings: BrowserBookmarkSettings, now: Date = Date(), alwaysNotify: Bool = false,
                 onUpdate: (@Sendable () -> Void)? = nil) {
        lock.lock()
        lastStampCheck = now
        latestSettings = settings
        notifyEvenIfUnchanged = notifyEvenIfUnchanged || alwaysNotify
        if let onUpdate { pendingCallbacks.append(onUpdate) }
        if loading { lock.unlock(); return }
        loading = true
        lock.unlock()
        queue.async { [self] in
            self.lock.lock()
            var changed = false
            // Apply preferences changed during a read before notifying the UI.
            while true {
                let current = self.latestSettings
                self.lock.unlock()
                changed = self.reloadOnQueue(settings: current, now: now) || changed
                self.lock.lock()
                if current == self.latestSettings { break }
            }
            self.loading = false
            let notify = changed || self.notifyEvenIfUnchanged
            self.notifyEvenIfUnchanged = false
            let callbacks = self.pendingCallbacks
            self.pendingCallbacks = []
            self.lock.unlock()
            if notify {
                DispatchQueue.main.async { callbacks.forEach { $0() } }
            }
        }
    }

    /// Synchronous reload (tests and callers that need fresh data). Runs on the same serial queue as
    /// background refreshes, so two reloads never interleave. Returns true when entries changed.
    @discardableResult
    func reload(settings: BrowserBookmarkSettings, now: Date = Date()) -> Bool {
        lock.lock(); latestSettings = settings; lock.unlock()
        return queue.sync { reloadOnQueue(settings: settings, now: now) }
    }

    private func reloadOnQueue(settings: BrowserBookmarkSettings, now: Date) -> Bool {
        lock.lock()
        guard settings.enabled else {
            let changed = !sources.isEmpty
            sources = []
            sourcesAt = nil
            bookmarkCache = [:]
            historyCache = [:]
            lock.unlock()
            return changed
        }
        bookmarkCache = bookmarkCache.filter { settings.isSourceEnabled($0.key) }
        historyCache = historyCache.filter { settings.includeHistory && settings.isSourceEnabled($0.key) }
        let rediscover = sourcesAt.map { now.timeIntervalSince($0) > 300 } ?? true
        lock.unlock()
        var changed = false
        var current: [BrowserSource]
        if rediscover {
            current = BrowserSourceDiscovery.discover(appSupport: appSupport, safariDir: safariDir, fileManager: fileManager)
            lock.lock()
            if current != sources { changed = true }
            sources = current
            sourcesAt = now
            let ids = Set(current.map(\.id))
            bookmarkCache = bookmarkCache.filter { ids.contains($0.key) }
            historyCache = historyCache.filter { ids.contains($0.key) }
            lock.unlock()
        } else {
            lock.lock(); current = sources; lock.unlock()
        }

        for source in current where settings.isSourceEnabled(source.id) {
            // Bookmarks: re-read when the file's stamp changed.
            lock.lock()
            let stillEnabled = latestSettings.enabled && latestSettings.isSourceEnabled(source.id)
            lock.unlock()
            guard stillEnabled else { continue }
            let stamp = self.stamp(source.bookmarksPath)
            lock.lock(); let cached = bookmarkCache[source.id]; lock.unlock()
            if cached == nil || cached?.stamp != stamp {
                let result: Cached
                if stamp == nil {
                    result = Cached(stamp: nil, entries: [], status: .ok(count: 0), loadedAt: now)
                } else {
                    do {
                        let list = try BrowserBookmarkParser.parse(source: source)
                        result = Cached(stamp: stamp, entries: list, status: .ok(count: list.count), loadedAt: now)
                    } catch BrowserBookmarkParser.ParseError.permissionDenied {
                        result = Cached(stamp: stamp, entries: [], status: .permissionDenied, loadedAt: now)
                    } catch {
                        result = Cached(stamp: stamp, entries: [], status: .failed, loadedAt: now)
                    }
                }
                lock.lock(); bookmarkCache[source.id] = result; lock.unlock()
                changed = true
            }

            // History: only when enabled, re-read when changed and the refresh interval has passed.
            guard settings.includeHistory, let historyPath = source.historyPath else { continue }
            lock.lock()
            let allowed = latestSettings.enabled && latestSettings.includeHistory && latestSettings.isSourceEnabled(source.id)
            let hCached = historyCache[source.id]
            lock.unlock()
            guard allowed else { continue }
            let hStamp = self.stamp(historyPath)
            let due = hCached.map { $0.stamp != hStamp && now.timeIntervalSince($0.loadedAt) >= historyRefreshInterval } ?? true
            guard due else { continue }
            let hResult: Cached
            do {
                let list = try BrowserHistoryReader.read(source: source, fileManager: fileManager)
                hResult = Cached(stamp: hStamp, entries: list, status: .ok(count: list.count), loadedAt: now)
            } catch BrowserBookmarkParser.ParseError.permissionDenied {
                hResult = Cached(stamp: hStamp, entries: [], status: .permissionDenied, loadedAt: now)
            } catch {
                hResult = Cached(stamp: hStamp, entries: [], status: .failed, loadedAt: now)
            }
            lock.lock(); historyCache[source.id] = hResult; lock.unlock()
            changed = true
        }
        return changed
    }

    private func stamp(_ path: String) -> FileStamp? {
        guard let attrs = try? fileManager.attributesOfItem(atPath: path),
              let mtime = attrs[.modificationDate] as? Date else { return nil }
        return FileStamp(mtime: mtime, size: (attrs[.size] as? NSNumber)?.intValue ?? 0)
    }
}
