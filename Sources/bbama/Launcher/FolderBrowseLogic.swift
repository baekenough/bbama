import Foundation

/// A launcher query that names a folder: `~/Desktop/` lists ~/Desktop, `~/Desktop/견적` lists it filtered by "견적".
struct FolderBrowseQuery: Equatable, Sendable {
    /// Absolute folder path without a trailing slash ("/" for the root).
    let directory: String
    /// Text after the last "/", used to filter the folder's entries.
    let filter: String
}

/// One item of a listed folder. Built from metadata only (resource values + lstat), never from file contents.
struct FolderBrowseEntry: Equatable, Sendable {
    let path: String
    /// NFC display name.
    let name: String
    /// A real folder (packages such as `.app` count as files).
    let isFolder: Bool
    /// Cloud "online-only" placeholder (SF_DATALESS): shown with a cloud note, never opened by bbama.
    let isOnlineOnly: Bool
    let modified: Date?
}

enum FolderBrowseSort: Sendable {
    case name
    case modified
}

/// Keys the launcher routes to folder navigation.
enum FolderBrowseKey: Sendable {
    case right
    case left
    case delete
}

enum FolderBrowseKeyAction: Equatable, Sendable {
    /// Replace the query with this folder query (→ on a folder row).
    case enter(query: String)
    /// Replace the query with the parent folder query and select `selectName` there (← / ⌫ on an empty filter).
    case parent(query: String, selectName: String)
    case passThrough
}

/// Pure rules for Alfred-style folder navigation in the launcher (no AppKit, no file system access).
enum FolderBrowseLogic {
    /// Most entries read from one folder (no recursion).
    static let listingCap = 2_000
    /// Most rows shown at once; typing narrows the list.
    static let displayCap = 200

    // MARK: Query parsing

    /// `~/…` or `/…` becomes a folder query. Anything else (including a bare `~`) is a normal search.
    static func parse(_ query: String, home: String) -> FolderBrowseQuery? {
        let q = query.precomposedStringWithCanonicalMapping
        let homeDir = normalizedDirectory(home.precomposedStringWithCanonicalMapping)
        let absolute: String
        if q.hasPrefix("~/") {
            absolute = homeDir + String(q.dropFirst(1))
        } else if q.hasPrefix("/") {
            absolute = q
        } else {
            return nil
        }
        let collapsed = collapseSlashes(absolute)
        guard let slash = collapsed.lastIndex(of: "/") else { return nil }
        let dirPart = String(collapsed[..<slash])
        let filter = String(collapsed[collapsed.index(after: slash)...])
        return FolderBrowseQuery(directory: dirPart.isEmpty ? "/" : dirPart, filter: filter)
    }

    /// Folder path as typed in the launcher: `~` for home, `~/Desktop` inside it, absolute elsewhere.
    static func displayPath(_ directory: String, home: String) -> String {
        let dir = normalizedDirectory(directory.precomposedStringWithCanonicalMapping)
        let homeDir = normalizedDirectory(home.precomposedStringWithCanonicalMapping)
        if dir == homeDir { return "~" }
        if dir.hasPrefix(homeDir + "/") { return "~" + dir.dropFirst(homeDir.count) }
        return dir
    }

    /// Query text that lists `directory` with an empty filter (always ends in "/").
    static func queryText(for directory: String, home: String) -> String {
        let display = displayPath(directory, home: home)
        return display == "/" ? "/" : display + "/"
    }

    /// Breadcrumb parts for the header: `["~", "Desktop", "회사"]` or `["/", "Applications"]`.
    static func breadcrumb(_ directory: String, home: String) -> [String] {
        let display = displayPath(directory, home: home)
        if display == "/" { return ["/"] }
        if display.hasPrefix("~") {
            return ["~"] + display.dropFirst().split(separator: "/").map(String.init)
        }
        return ["/"] + display.split(separator: "/").map(String.init)
    }

    /// `parentPath` for folder rows and `folderPath` for file rows: relative to home ("~" for home itself).
    static func rowParentLabel(_ directory: String, home: String) -> String {
        let display = displayPath(directory, home: home)
        if display == "~" { return "~" }
        if display.hasPrefix("~/") { return String(display.dropFirst(2)) }
        return display
    }

    // MARK: Sorting and filtering

    /// Folders first, then files; by name (Finder order) or newest first.
    static func sorted(_ entries: [FolderBrowseEntry], by sort: FolderBrowseSort = .name) -> [FolderBrowseEntry] {
        entries.sorted { a, b in
            if a.isFolder != b.isFolder { return a.isFolder }
            if sort == .modified {
                let da = a.modified ?? .distantPast
                let db = b.modified ?? .distantPast
                if da != db { return da > db }
            }
            let order = a.name.localizedStandardCompare(b.name)
            if order != .orderedSame { return order == .orderedAscending }
            return a.path < b.path
        }
    }

    /// Keeps entries whose name contains the filter (case-insensitive, NFC), or whose initial consonants contain a
    /// choseong-only filter (`ㄱㅈ` → 견적서). Name-prefix matches come first; otherwise the input order is kept.
    static func filtered(_ entries: [FolderBrowseEntry], by filter: String) -> [FolderBrowseEntry] {
        let needle = filter.precomposedStringWithCanonicalMapping.lowercased()
        guard !needle.isEmpty else { return entries }
        let choseongOnly = needle.unicodeScalars.allSatisfy { compatibilityChoseong.contains($0) }
        var prefix: [FolderBrowseEntry] = []
        var contains: [FolderBrowseEntry] = []
        var initials: [FolderBrowseEntry] = []
        for entry in entries {
            let name = entry.name.precomposedStringWithCanonicalMapping.lowercased()
            if name.hasPrefix(needle) {
                prefix.append(entry)
            } else if name.contains(needle) {
                contains.append(entry)
            } else if choseongOnly && choseong(of: name).contains(needle) {
                initials.append(entry)
            }
        }
        return prefix + contains + initials
    }

    /// Hangul syllables replaced by their initial consonant (compatibility jamo); other characters kept.
    static func choseong(of text: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.precomposedStringWithCanonicalMapping.unicodeScalars {
            let v = scalar.value
            if v >= 0xAC00 && v <= 0xD7A3 {
                out.append(choseongTable[Int((v - 0xAC00) / 588)])
            } else {
                out.append(scalar)
            }
        }
        return String(out)
    }

    // MARK: Keys

    /// What a key press does in the search field. Only plain keys with the cursor at the end of the query (no
    /// selection, no IME composition) navigate; everything else keeps its normal text-editing meaning.
    ///
    /// - → on a folder row enters it (on file rows → keeps opening the ⌘K action menu).
    /// - ← or ⌫ on a folder query with an empty filter (`~/Desktop/`) goes to the parent folder. ⌫ on `~/` or `/`
    ///   just deletes, so the query can still be erased; ← on `~/` goes up to `/Users/`.
    static func route(
        key: FolderBrowseKey,
        query: String,
        selection: NSRange,
        hasMarkedText: Bool,
        hasModifiers: Bool,
        selectedFolderPath: String?,
        home: String
    ) -> FolderBrowseKeyAction {
        guard !hasMarkedText, !hasModifiers,
              selection.length == 0, selection.location == query.utf16.count else { return .passThrough }
        switch key {
        case .right:
            guard let folder = selectedFolderPath else { return .passThrough }
            return .enter(query: queryText(for: folder, home: home))
        case .left, .delete:
            guard query.hasSuffix("/"), let parsed = parse(query, home: home), parsed.filter.isEmpty,
                  parsed.directory != "/" else { return .passThrough }
            if key == .delete && parsed.directory == normalizedDirectory(home.precomposedStringWithCanonicalMapping) {
                return .passThrough
            }
            let parent = (parsed.directory as NSString).deletingLastPathComponent
            let name = (parsed.directory as NSString).lastPathComponent
            return .parent(query: queryText(for: parent.isEmpty ? "/" : parent, home: home), selectName: name)
        }
    }

    // MARK: Helpers

    private static let choseongTable: [Unicode.Scalar] = "ㄱㄲㄴㄷㄸㄹㅁㅂㅃㅅㅆㅇㅈㅉㅊㅋㅌㅍㅎ".unicodeScalars.map { $0 }
    private static let compatibilityChoseong = Set(choseongTable)

    private static func normalizedDirectory(_ path: String) -> String {
        var p = collapseSlashes(path)
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    private static func collapseSlashes(_ path: String) -> String {
        var out = ""
        var lastWasSlash = false
        for ch in path {
            if ch == "/" {
                if lastWasSlash { continue }
                lastWasSlash = true
            } else {
                lastWasSlash = false
            }
            out.append(ch)
        }
        return out
    }
}
