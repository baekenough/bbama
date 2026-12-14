import Foundation

// Pure model + rules for snippets (no AppKit), so they can be unit-tested in isolation.
// The AppKit side (storage, launcher paste-back, auto-expansion while typing) lives in SnippetCenter.swift.

/// User settings for snippets. Off by default; the snippet texts themselves live in snippets.json, not settings.json.
struct SnippetSettings: Codable, Equatable, Sendable {
    /// When the typed keyword is replaced during auto-expansion.
    enum Trigger: String, Codable, CaseIterable, Sendable {
        /// As soon as the whole keyword has been typed (Alfred's default).
        case immediate
        /// After the keyword followed by a space (the space is kept).
        case space
    }

    var enabled: Bool = false
    /// Replace keywords typed in any app (needs Accessibility). Off until the user turns it on.
    var autoExpand: Bool = false
    var trigger: Trigger = .immediate
    /// Put the previous clipboard back after a snippet has been pasted.
    var restoreClipboard: Bool = true
    /// Auto-expansion never runs while one of these apps is in front.
    var excludedBundleIDs: [String] = SnippetSettings.defaultExcludedBundleIDs

    /// Password managers and Keychain Access (secure text fields are skipped anyway via Secure Input).
    static let defaultExcludedBundleIDs = [
        "com.apple.keychainaccess",
        "com.apple.Passwords",
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.bitwarden.desktop",
        "com.lastpass.LastPass",
        "me.proton.pass.electron",
        "org.keepassxc.keepassxc",
    ]

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SnippetSettings()
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? d.enabled
        autoExpand = (try? c.decodeIfPresent(Bool.self, forKey: .autoExpand)) ?? d.autoExpand
        trigger = (try? c.decodeIfPresent(Trigger.self, forKey: .trigger)) ?? d.trigger
        restoreClipboard = (try? c.decodeIfPresent(Bool.self, forKey: .restoreClipboard)) ?? d.restoreClipboard
        excludedBundleIDs = (try? c.decodeIfPresent([String].self, forKey: .excludedBundleIDs)) ?? d.excludedBundleIDs
    }
}

struct Snippet: Codable, Equatable, Identifiable, Sendable {
    var id: UUID = UUID()
    /// e.g. `;acc`. Matched without the leading `;` in the launcher.
    var keyword: String = ""
    var name: String = ""
    var text: String = ""

    init(id: UUID = UUID(), keyword: String = "", name: String = "", text: String = "") {
        self.id = id
        self.keyword = keyword
        self.name = name
        self.text = text
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        keyword = (try? c.decodeIfPresent(String.self, forKey: .keyword)) ?? ""
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        text = (try? c.decodeIfPresent(String.self, forKey: .text)) ?? ""
    }

    /// Name for display: the name, else the keyword, else the first line of the text.
    var displayName: String {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !n.isEmpty { return n }
        let k = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        if !k.isEmpty { return k }
        return text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    }
}

/// On-disk format of snippets.json (also the export/import format).
struct SnippetLibrary: Codable, Equatable, Sendable {
    var version: Int = 1
    var snippets: [Snippet] = []

    init(snippets: [Snippet] = []) { self.snippets = snippets }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = (try? c.decodeIfPresent(Int.self, forKey: .version)) ?? 1
        snippets = (try? c.decodeIfPresent([Snippet].self, forKey: .snippets)) ?? []
    }

    /// Accepts `{"snippets": [...]}` or a bare `[...]` array (handy for hand-written import files).
    static func decodeLenient(_ data: Data) -> SnippetLibrary? {
        let decoder = JSONDecoder()
        if let lib = try? decoder.decode(SnippetLibrary.self, from: data),
           (try? JSONSerialization.jsonObject(with: data)) is [String: Any] {
            return lib
        }
        if let list = try? decoder.decode([Snippet].self, from: data) {
            return SnippetLibrary(snippets: list)
        }
        return nil
    }

    func encoded() -> Data? {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try? e.encode(self)
    }

    /// Appends imported snippets whose keyword is new (empty keywords are always added). Returns (added, skipped).
    mutating func merge(_ incoming: [Snippet]) -> (added: Int, skipped: Int) {
        var keys = Set(snippets.map { SnippetSearch.key($0.keyword) }.filter { !$0.isEmpty })
        var added = 0, skipped = 0
        for var s in incoming {
            let k = SnippetSearch.key(s.keyword)
            if !k.isEmpty && keys.contains(k) { skipped += 1; continue }
            if snippets.contains(where: { $0.id == s.id }) { s.id = UUID() }
            snippets.append(s)
            if !k.isEmpty { keys.insert(k) }
            added += 1
        }
        return (added, skipped)
    }
}

// MARK: - Launcher search

enum SnippetSearch {
    /// `;계좌`, `;` → snippet search. Also the words `sn` / `스니펫` (+ space + text), like `cb` for the clipboard.
    static let keywords = ["sn", "스니펫"]

    /// Search text for a snippet launcher query ("" lists everything); nil when the query is not a snippet query.
    static func parse(_ query: String) -> String? {
        let q = query.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.hasPrefix(";") {
            return String(q.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for keyword in keywords {
            guard q.count >= keyword.count else { continue }
            let head = String(q.prefix(keyword.count))
            guard head.caseInsensitiveCompare(keyword) == .orderedSame else { continue }
            let rest = q.dropFirst(keyword.count)
            if rest.isEmpty { return "" }
            if let first = rest.first, first.isWhitespace {
                return rest.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }

    /// Comparable form of a keyword: NFC, lower-cased, without one leading `;`.
    static func key(_ keyword: String) -> String {
        var k = normalize(keyword.trimmingCharacters(in: .whitespacesAndNewlines))
        if k.hasPrefix(";") { k.removeFirst() }
        return k
    }

    static func normalize(_ s: String) -> String {
        s.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// Snippets matching `text`, best first: exact keyword, keyword prefix, name prefix, keyword/name contains,
    /// text contains, then "every word appears somewhere". Empty text keeps the saved order.
    static func rank(_ snippets: [Snippet], text: String, limit: Int = 30) -> [Snippet] {
        let q = key(text)
        guard !q.isEmpty else { return Array(snippets.prefix(limit)) }
        let words = normalize(text).split(whereSeparator: \.isWhitespace).map(String.init)
        var scored: [(Int, Int, Snippet)] = []
        for (i, s) in snippets.enumerated() {
            let k = key(s.keyword)
            let name = normalize(s.name)
            let body = normalize(s.text)
            var score = 0
            if !k.isEmpty && k == q { score = 100 }
            else if !k.isEmpty && k.hasPrefix(q) { score = 80 }
            else if name.hasPrefix(q) { score = 60 }
            else if k.contains(q) || name.contains(q) { score = 50 }
            else if body.contains(q) { score = 20 }
            else {
                let hay = k + "\n" + name + "\n" + body
                if !words.isEmpty && words.allSatisfy({ hay.contains($0.hasPrefix(";") ? String($0.dropFirst()) : $0) }) {
                    score = 10
                }
            }
            if score > 0 { scored.append((score, i, s)) }
        }
        scored.sort { $0.0 != $1.0 ? $0.0 > $1.0 : $0.1 < $1.1 }
        return scored.prefix(limit).map(\.2)
    }

    /// One-line preview of the text for a launcher row.
    static func preview(_ text: String, maxLength: Int = 80) -> String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ⏎ ")
        return flat.count > maxLength ? String(flat.prefix(maxLength)) + "…" : flat
    }
}

/// A launcher row for snippets: a snippet, or a hint when nothing matches.
struct SnippetMatch: Identifiable, Sendable {
    let snippet: Snippet?
    let hint: String?

    var id: String { snippet.map { $0.id.uuidString } ?? "hint" }

    static func rows(for snippets: [Snippet], searchText: String, totalCount: Int) -> [SnippetMatch] {
        let found = SnippetSearch.rank(snippets, text: searchText)
        if !found.isEmpty { return found.map { SnippetMatch(snippet: $0, hint: nil) } }
        let hint = totalCount == 0
            ? "아직 스니펫이 없습니다 · 설정 → 스니펫에서 추가하세요"
            : "‘\(searchText)’와(과) 맞는 스니펫이 없습니다"
        return [SnippetMatch(snippet: nil, hint: hint)]
    }
}

// MARK: - Placeholders

struct SnippetExpansion: Equatable, Sendable {
    var text: String
    /// Characters between `{cursor}` and the end of the text (left-arrow presses after pasting); nil = no `{cursor}`.
    var cursorOffsetFromEnd: Int?
}

/// `{date}` 2026-12-14 · `{date:yyyy년 M월 d일}` · `{date+7}` / `{date-1:MM/dd}` (days) · `{time}` 14:05 ·
/// `{datetime}` · `{weekday}` 월요일 · `{clipboard}` · `{cursor}` · `{{` for a literal `{`. Unknown `{…}` stays as typed.
enum SnippetPlaceholders {
    static func expand(_ text: String, now: Date = Date(), clipboard: String? = nil,
                       timeZone: TimeZone = .current) -> SnippetExpansion {
        var out = ""
        var cursorAt: Int? = nil
        var i = text.startIndex
        while i < text.endIndex {
            let ch = text[i]
            if ch == "{" {
                let next = text.index(after: i)
                if next < text.endIndex, text[next] == "{" {
                    out.append("{")
                    i = text.index(after: next)
                    continue
                }
                if let close = text[next...].prefix(80).firstIndex(of: "}") {
                    let token = String(text[next..<close])
                    if token == "cursor" {
                        if cursorAt == nil { cursorAt = out.count }
                        i = text.index(after: close)
                        continue
                    }
                    if let value = resolve(token, now: now, clipboard: clipboard, timeZone: timeZone) {
                        out.append(value)
                        i = text.index(after: close)
                        continue
                    }
                }
            }
            out.append(ch)
            i = text.index(after: i)
        }
        return SnippetExpansion(text: out, cursorOffsetFromEnd: cursorAt.map { out.count - $0 })
    }

    static func resolve(_ token: String, now: Date, clipboard: String?, timeZone: TimeZone) -> String? {
        switch token {
        case "time": return format(now, "HH:mm", timeZone)
        case "datetime": return format(now, "yyyy-MM-dd HH:mm", timeZone)
        case "weekday": return format(now, "EEEE", timeZone)
        case "clipboard": return clipboard ?? ""
        default: break
        }
        // date, date:FMT, date+N, date-N, date+N:FMT
        guard token.hasPrefix("date") else { return nil }
        var rest = Substring(token.dropFirst(4))
        var fmt = "yyyy-MM-dd"
        if let colon = rest.firstIndex(of: ":") {
            let f = String(rest[rest.index(after: colon)...])
            if !f.isEmpty { fmt = f }
            rest = rest[..<colon]
        }
        var days = 0
        if !rest.isEmpty {
            guard let sign = rest.first, sign == "+" || sign == "-",
                  rest.count >= 2, rest.count <= 5,
                  let n = Int(rest.dropFirst()), rest.dropFirst().allSatisfy(\.isASCII) else { return nil }
            days = sign == "-" ? -n : n
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        guard let day = cal.date(byAdding: .day, value: days, to: now) else { return nil }
        return format(day, fmt, timeZone)
    }

    private static func format(_ date: Date, _ fmt: String, _ tz: TimeZone) -> String {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "ko_KR")
        f.timeZone = tz
        f.dateFormat = fmt
        return f.string(from: date)
    }
}

// MARK: - Auto-expansion while typing

/// Last characters typed in the front app (never persisted or logged).
struct SnippetTypingBuffer: Equatable {
    private(set) var text: String = ""
    let capacity: Int

    init(capacity: Int = 64) { self.capacity = capacity }

    mutating func type(_ s: String) {
        text += s
        if text.count > capacity { text = String(text.suffix(capacity)) }
    }

    mutating func backspace() {
        if !text.isEmpty { text.removeLast() }
    }

    mutating func reset() { text = "" }
}

/// What a key press means for the typing buffer.
enum SnippetKeyAction: Equatable {
    case type(String)
    case backspace
    case reset
    case ignore

    /// `keyCode` is the virtual key code; `characters` is what the key produced (NSEvent.characters).
    static func classify(keyCode: UInt16, command: Bool, control: Bool, option: Bool, characters: String?) -> SnippetKeyAction {
        if command || control || option { return .reset }
        switch keyCode {
        case 51: return .backspace                    // delete ⌫
        case 49: return .type(" ")                    // space
        case 36, 76, 48, 53, 117,                     // return, enter, tab, escape, forward delete
             123, 124, 125, 126,                      // arrows
             115, 116, 119, 121:                      // home, page up, end, page down
            return .reset
        default: break
        }
        guard let chars = characters, !chars.isEmpty else { return .ignore }
        if chars.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) { return .reset }
        return .type(chars)
    }
}

struct SnippetAutoMatch: Equatable {
    let snippet: Snippet
    /// Backspaces needed to remove what was typed (keyword, plus the space in `.space` mode).
    let deleteCount: Int
    /// Typed again after the snippet (the space in `.space` mode).
    let suffix: String
}

enum SnippetAutoExpand {
    /// Keywords usable while typing: 2–32 printable ASCII characters (IME composition makes Korean keywords
    /// unreliable, so those work from the launcher only).
    static func isEligible(_ keyword: String) -> Bool {
        let k = keyword
        guard (2...32).contains(k.count) else { return false }
        return k.unicodeScalars.allSatisfy { $0.value >= 0x21 && $0.value <= 0x7E }
    }

    /// The snippet whose keyword was just completed in `buffer`, if any (longest keyword wins; exact case).
    /// A keyword that starts with a letter or digit must start a word, so `acc` does not fire inside `tacc`.
    static func match(buffer: String, snippets: [Snippet], trigger: SnippetSettings.Trigger) -> SnippetAutoMatch? {
        var typed = buffer
        var suffix = ""
        if trigger == .space {
            guard typed.hasSuffix(" ") else { return nil }
            typed.removeLast()
            suffix = " "
        }
        var best: Snippet? = nil
        for s in snippets where isEligible(s.keyword) && typed.hasSuffix(s.keyword) {
            let before = typed.dropLast(s.keyword.count).last
            if let first = s.keyword.first, first.isLetter || first.isNumber,
               let b = before, b.isLetter || b.isNumber {
                continue
            }
            if best == nil || s.keyword.count > best!.keyword.count { best = s }
        }
        guard let hit = best else { return nil }
        return SnippetAutoMatch(snippet: hit, deleteCount: hit.keyword.count + suffix.count, suffix: suffix)
    }
}

/// Whether auto-expansion may look at / act on the current key press.
enum SnippetExpansionGate {
    static func allows(settings: SnippetSettings, accessibilityTrusted: Bool, secureInput: Bool,
                       frontBundleID: String?, ownBundleID: String?) -> Bool {
        guard settings.enabled, settings.autoExpand, accessibilityTrusted, !secureInput else { return false }
        if let front = frontBundleID {
            if let own = ownBundleID, front == own { return false }
            if settings.excludedBundleIDs.contains(where: { $0.caseInsensitiveCompare(front) == .orderedSame }) {
                return false
            }
        }
        return true
    }
}

// MARK: - Validation (settings UI)

enum SnippetValidation {
    struct Issue: Equatable {
        enum Level { case error, info }
        let level: Level
        let message: String
    }

    static func issues(for snippet: Snippet, in all: [Snippet], trigger: SnippetSettings.Trigger) -> [Issue] {
        var out: [Issue] = []
        let kw = snippet.keyword
        let trimmed = kw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            out.append(Issue(level: .error, message: "키워드를 입력하세요 (예: ;acc)"))
            return out
        }
        if kw.contains(where: \.isWhitespace) {
            out.append(Issue(level: .error, message: "키워드에는 공백을 넣을 수 없습니다"))
        }
        let k = SnippetSearch.key(kw)
        if all.contains(where: { $0.id != snippet.id && SnippetSearch.key($0.keyword) == k }) {
            out.append(Issue(level: .error, message: "같은 키워드가 이미 있습니다"))
        }
        if snippet.text.isEmpty {
            out.append(Issue(level: .error, message: "넣을 내용을 입력하세요"))
        }
        if !SnippetAutoExpand.isEligible(kw) {
            out.append(Issue(level: .info, message: "한글·특수 문자가 있거나 너무 짧아 자동 바꾸기는 안 되고, 런처(;)에서만 쓸 수 있습니다"))
        } else {
            if let first = kw.first, first.isLetter || first.isNumber {
                out.append(Issue(level: .info, message: "글을 쓰다 잘못 바뀌지 않게 ;처럼 기호로 시작하는 키워드를 권장합니다"))
            }
            if trigger == .immediate,
               let longer = all.first(where: { $0.id != snippet.id && SnippetAutoExpand.isEligible($0.keyword)
                                                && $0.keyword.count > kw.count && $0.keyword.hasPrefix(kw) }) {
                out.append(Issue(level: .info, message: "‘\(longer.keyword)’를 칠 때 이 스니펫이 먼저 바뀝니다 (설정에서 「스페이스 후」로 바꾸면 해결)"))
            }
        }
        return out
    }
}
