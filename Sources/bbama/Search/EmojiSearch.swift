import Foundation

/// One emoji with its Korean and English names and keywords (Unicode CLDR annotations).
struct EmojiEntry: Equatable, Sendable {
    let emoji: String
    let koName: String
    let koKeywords: [String]
    let enName: String
    let enKeywords: [String]
    /// Position in the system emoji picker order.
    let order: Int

    // Lower-cased, NFC search forms, computed once.
    let searchNames: [String]
    let searchKeywords: [String]
    let koChoseong: [String]

    init(emoji: String, koName: String, koKeywords: [String], enName: String, enKeywords: [String], order: Int) {
        self.emoji = emoji
        self.koName = koName
        self.koKeywords = koKeywords
        self.enName = enName
        self.enKeywords = enKeywords
        self.order = order
        searchNames = [koName, enName].map(EmojiSearch.normalize)
        searchKeywords = (koKeywords + enKeywords).map(EmojiSearch.normalize)
        koChoseong = ([koName] + koKeywords).map(EmojiSearch.choseong)
    }
}

/// A matched emoji row in the launcher.
struct EmojiMatch: Equatable, Sendable {
    let entry: EmojiEntry
    let score: Int

    var emoji: String { entry.emoji }
}

enum EmojiCatalog {
    /// Parsed once on first use from the bundled table.
    static let all: [EmojiEntry] = parse(EmojiTableData.tsv)

    static func parse(_ tsv: String) -> [EmojiEntry] {
        var out: [EmojiEntry] = []
        out.reserveCapacity(2_000)
        for line in tsv.split(separator: "\n", omittingEmptySubsequences: true) {
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard f.count == 5, !f[0].isEmpty else { continue }
            func list(_ s: String) -> [String] { s.isEmpty ? [] : s.split(separator: "|").map(String.init) }
            out.append(EmojiEntry(emoji: f[0], koName: f[1], koKeywords: list(f[2]), enName: f[3], enKeywords: list(f[4]), order: out.count))
        }
        return out
    }
}

/// Launcher query rules: a query that starts with ':' searches emoji (":하트", ":heart", ":ㅎㅌ").
/// Times like "10:30" or filters like "폴더:위탁" never start with ':' and are left alone.
enum EmojiQuery {
    /// Search text after the leading ':' (may be empty: ":" alone lists recent emoji), or nil when this is not an emoji query.
    static func parse(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(":") else { return nil }
        let rest = trimmed.dropFirst()
        // "::" or ":)" style text is not a search; ":" followed by a letter, Hangul or nothing is.
        if let first = rest.first, !(first.isLetter || first.isNumber || first == " ") { return nil }
        return rest.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum EmojiSearch {
    static let defaultLimit = 12

    /// Everyday emoji that win ties against rarer ones with a similar keyword ("heart" -> ❤️, "감사" -> 🙏).
    static let common: Set<String> = [
        "❤️", "👍", "😂", "🤣", "🙏", "😭", "😊", "😍", "🥰", "👏", "🔥", "✨", "🎉", "😅", "😆", "😁", "🙌",
        "💯", "✅", "😢", "😘", "😉", "👌", "🤔", "😎", "🙂", "💕", "😀", "☺️", "😳", "🤗", "💪", "👋", "🙇",
        "🫶", "🎂", "⭐", "💡",
    ]
    static let commonBonus = 8

    /// Initial consonants of Hangul syllables ("하트" -> "ㅎㅌ"); other characters are kept as they are.
    static func choseong(_ s: String) -> String {
        let table: [Character] = Array("ㄱㄲㄴㄷㄸㄹㅁㅂㅃㅅㅆㅇㅈㅉㅊㅋㅌㅍㅎ")
        var out = ""
        for scalar in s.unicodeScalars {
            let v = scalar.value
            if v >= 0xAC00 && v <= 0xD7A3 {
                out.append(table[Int((v - 0xAC00) / 588)])
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    static func isChoseongOnly(_ s: String) -> Bool {
        !s.isEmpty && s.unicodeScalars.allSatisfy { (0x3131...0x314E).contains($0.value) }
    }

    static func normalize(_ s: String) -> String {
        s.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// Score of one search word against an emoji (0 = no match).
    static func score(word: String, entry: EmojiEntry) -> Int {
        let names = entry.searchNames
        let keywords = entry.searchKeywords
        if names.contains(word) { return 110 }
        // A whole word of the name ("heart" in "red heart", "하트" in "빨간색 하트") ranks above keyword-only hits.
        let nameWord = names.contains { $0.split(separator: " ").contains { $0 == word } }
        if keywords.contains(word) { return nameWord ? 95 : 90 }
        if nameWord { return 88 }
        if names.contains(where: { $0.hasPrefix(word) }) { return 80 }
        if keywords.contains(where: { $0.hasPrefix(word) }) { return 70 }
        // English words inside a name ("thumbs" in "thumbs up").
        if names.contains(where: { $0.split(separator: " ").contains { $0.hasPrefix(word) } }) { return 65 }
        if word.count >= 2 {
            if names.contains(where: { $0.contains(word) }) { return 60 }
            if keywords.contains(where: { $0.contains(word) }) { return 50 }
        }
        if isChoseongOnly(word) {
            let cho = entry.koChoseong
            if cho.first == word { return 48 }
            if cho.contains(word) { return 45 }
            if cho.contains(where: { $0.hasPrefix(word) }) { return 40 }
            if word.count >= 2 && cho.contains(where: { $0.contains(word) }) { return 30 }
        }
        return 0
    }

    /// Emoji for a search text. Every word must match; recent emoji get a small boost and fill an empty search.
    static func search(_ text: String, recent: [String] = [], in catalog: [EmojiEntry] = EmojiCatalog.all,
                       limit: Int = defaultLimit) -> [EmojiMatch] {
        let words = normalize(text).split(whereSeparator: { $0 == " " }).map(String.init)
        let recentRank = Dictionary(recent.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        if words.isEmpty {
            let recentEntries = recent.compactMap { r in catalog.first { $0.emoji == r } }
            let rest = catalog.filter { recentRank[$0.emoji] == nil }
            return (recentEntries + rest).prefix(limit).map { EmojiMatch(entry: $0, score: 0) }
        }
        var matches: [EmojiMatch] = []
        for entry in catalog {
            var total = 0
            var ok = true
            for word in words {
                let s = score(word: word, entry: entry)
                if s == 0 { ok = false; break }
                total += s
            }
            guard ok else { continue }
            if common.contains(entry.emoji) { total += commonBonus }
            if let r = recentRank[entry.emoji] { total += max(1, 15 - r) }
            matches.append(EmojiMatch(entry: entry, score: total))
        }
        // Equal scores keep the system emoji picker order (common faces and hearts come first).
        matches.sort { $0.score != $1.score ? $0.score > $1.score : $0.entry.order < $1.entry.order }
        return Array(matches.prefix(limit))
    }
}

/// Recently used emoji (most recent first), kept in UserDefaults.
enum RecentEmoji {
    static let key = "bbama.recentEmoji"
    static let maxCount = 24

    static func load(_ defaults: UserDefaults = .standard) -> [String] {
        defaults.stringArray(forKey: key) ?? []
    }

    static func updated(_ list: [String], using emoji: String) -> [String] {
        Array(([emoji] + list.filter { $0 != emoji }).prefix(maxCount))
    }

    static func record(_ emoji: String, _ defaults: UserDefaults = .standard) {
        defaults.set(updated(load(defaults), using: emoji), forKey: key)
    }
}
