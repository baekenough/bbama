import Foundation

/// Replaces Korean personal / financial identifiers with placeholder tokens before any text is
/// handed to an AI CLI. Runs locally and is deterministic (same input -> same output), so the
/// prompt-cache-friendly catalog stays byte-stable.
///
/// Rules (applied in this order; a token never contains digits, so later rules cannot re-match it):
/// - 이메일: `local@domain.tld`.
/// - 주민번호 / 법인번호: `6 digits - 7 digits` (spaces around `-` allowed, last 6 may be `*`).
///   Preceded by "법인" within 12 chars -> 법인번호. Otherwise a valid YYMMDD + 7th digit 1-8 -> 주민번호,
///   anything else of that shape -> 법인번호. Without the hyphen, 13 digits are masked only when
///   "주민"/"법인"/"등록번호"/"생년" appears just before (product barcodes such as 880... are 13 digits too).
/// - 사업자번호: `3-2-5` digits. Without hyphens, 10 digits only with a valid checksum AND "사업자"/"등록번호" before it.
/// - 카드번호: four groups of 4 (or 4-6-5) separated by `-` or space (`*` allowed after the first group).
///   Without separators, 15-16 digits that pass the Luhn check.
/// - 전화번호: mobile `01X` (separators optional, `+82` accepted), landline `02` / `0XX` / `070` / `050X`
///   with separators, and `(02) 123-4567`.
/// - 계좌번호: hyphen-separated digit groups (each >= 2 digits) totaling 10-14 digits, with 3+ groups, or
///   2 groups after an account keyword (계좌, 입금, 은행, 예금주, 통장 or a bank name). Not masked when it
///   starts with a date (`2026-12-11-...`, `20261211-...`). Unseparated 10-14 digits only after such a keyword.
///
/// Every number pattern needs a non-digit on both sides and is not glued to another `-digit` group, so
/// pieces of longer IDs (e.g. HomeTax approval numbers `20260817-10260817-42611241`) are left alone.
/// Not masked on purpose: dates (`2026-12-11`, `2026.12.11`), amounts (`1,298,000`, `15,000,000원`),
/// versions (`0.1.3`), short numbers, and representative numbers like `1588-1234`.
enum SensitiveDataMasker {
    enum Kind: String, CaseIterable {
        case email = "이메일"
        case residentNumber = "주민번호"
        case corporateNumber = "법인번호"
        case businessNumber = "사업자번호"
        case cardNumber = "카드번호"
        case phoneNumber = "전화번호"
        case accountNumber = "계좌번호"

        var token: String { "[\(rawValue)]" }
    }

    /// Masks every identifier in `text`. Empty or digit-free text is returned unchanged.
    static func mask(_ text: String) -> String {
        guard !text.isEmpty, text.contains(where: { $0.isASCII && ($0.isNumber || $0 == "@") }) else {
            return text
        }
        var out = text
        for rule in rules {
            out = rule.apply(to: out)
        }
        return out
    }

    /// For text that may have been cut mid-number (e.g. a stored excerpt): drops a trailing run of
    /// digits / separators that holds 6+ digits, since its full form can no longer be recognized.
    static func dropTrailingPartialNumber(_ text: String) -> String {
        var end = text.endIndex
        var digits = 0
        while end > text.startIndex {
            let prev = text.index(before: end)
            let c = text[prev]
            if c.isASCII && c.isNumber {
                digits += 1
            } else if c == "-" || c == "*" || c == " " || c == "." {
                // separator inside a number
            } else {
                break
            }
            end = prev
        }
        guard digits >= 6 else { return text }
        return String(text[..<end])
    }

    // MARK: - Rules

    /// Immutable after creation (NSRegularExpression is thread-safe for matching), so sharing it is safe.
    private struct Rule: @unchecked Sendable {
        let regex: NSRegularExpression
        /// Returns the kind to mask as, or nil to keep the match. `before` is the text just before it.
        let classify: @Sendable (_ match: String, _ before: Substring) -> Kind?

        func apply(to text: String) -> String {
            let ns = text as NSString
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            guard !matches.isEmpty else { return text }
            var result = ""
            var cursor = 0
            for m in matches {
                let r = m.range
                let matched = ns.substring(with: r)
                let beforeStart = max(0, r.location - 20)
                let before = Substring(ns.substring(with: NSRange(location: beforeStart, length: r.location - beforeStart)))
                guard let kind = classify(matched, before) else { continue }
                result += ns.substring(with: NSRange(location: cursor, length: r.location - cursor))
                result += kind.token
                cursor = r.location + r.length
            }
            result += ns.substring(from: cursor)
            return result
        }
    }

    /// Left: not preceded by a digit, nor by a `digit-` (middle of a hyphenated ID).
    private static let L = #"(?<![0-9])(?<![0-9]-)"#
    /// Right: not followed by a digit, nor by `-digit`.
    private static let R = #"(?![0-9])(?!-[0-9])"#

    private static func re(_ pattern: String) -> NSRegularExpression {
        // Patterns are compile-time constants; a bad one is a programming error.
        try! NSRegularExpression(pattern: pattern, options: [])
    }

    /// Words that mark a following number as a bank account ("은행" also covers 국민은행, 우리은행, ...).
    /// Bare 우리 / 하나 / 기업 are left out on purpose: they are everyday words.
    private static let accountKeywords = [
        "계좌", "입금", "송금", "은행", "예금주", "통장", "Account", "account",
        "신한", "농협", "카카오뱅크", "토스뱅크", "케이뱅크", "우체국", "새마을", "신협", "수협",
        "KB", "NH", "IBK"
    ]

    private static func has(_ before: Substring, _ words: [String], within n: Int = 20) -> Bool {
        let window = before.suffix(n)
        return words.contains { window.contains($0) }
    }

    private static func digits(_ s: String) -> [Int] {
        s.compactMap { $0.isASCII ? $0.wholeNumberValue : nil }
    }

    /// YYMMDD with month 01-12 and day 01-31.
    private static func isPlausibleYYMMDD(_ d: [Int]) -> Bool {
        guard d.count >= 6 else { return false }
        let month = d[2] * 10 + d[3]
        let day = d[4] * 10 + d[5]
        return (1...12).contains(month) && (1...31).contains(day)
    }

    /// YYYYMMDD starting with 19 or 20.
    private static func isPlausibleYYYYMMDD(_ d: [Int]) -> Bool {
        guard d.count == 8 else { return false }
        let century = d[0] * 10 + d[1]
        let month = d[4] * 10 + d[5]
        let day = d[6] * 10 + d[7]
        return (century == 19 || century == 20) && (1...12).contains(month) && (1...31).contains(day)
    }

    static func isValidBusinessNumber(_ d: [Int]) -> Bool {
        guard d.count == 10 else { return false }
        let w = [1, 3, 7, 1, 3, 7, 1, 3, 5]
        var sum = 0
        for i in 0..<9 { sum += d[i] * w[i] }
        sum += (d[8] * 5) / 10
        return (10 - sum % 10) % 10 == d[9]
    }

    static func passesLuhn(_ d: [Int]) -> Bool {
        guard d.count >= 12 else { return false }
        var sum = 0
        for (i, digit) in d.reversed().enumerated() {
            if i % 2 == 1 {
                let x = digit * 2
                sum += x > 9 ? x - 9 : x
            } else {
                sum += digit
            }
        }
        return sum % 10 == 0
    }

    private static let rules: [Rule] = [
        // 이메일
        Rule(regex: re(#"[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}"#)) { _, _ in .email },

        // 주민번호 / 법인번호 (6-7, hyphenated)
        Rule(regex: re(L + #"[0-9]{6} ?- ?[0-9][0-9*]{6}"# + R)) { m, before in
            if has(before, ["법인"], within: 12) { return .corporateNumber }
            let d = digits(m)
            if isPlausibleYYMMDD(d), d.count >= 7, (1...8).contains(d[6]) { return .residentNumber }
            return .corporateNumber
        },
        // 13 digits, no hyphen: only with an ID keyword just before (barcodes are 13 digits too)
        Rule(regex: re(L + #"[0-9]{13}"# + R)) { m, before in
            if has(before, ["법인"], within: 12) { return .corporateNumber }
            guard has(before, ["주민", "등록번호", "생년"], within: 12) else { return nil }
            let d = digits(m)
            return isPlausibleYYMMDD(d) && (1...8).contains(d[6]) ? .residentNumber : .corporateNumber
        },

        // 사업자번호
        Rule(regex: re(L + #"[0-9]{3}-[0-9]{2}-[0-9]{5}"# + R)) { _, _ in .businessNumber },
        Rule(regex: re(L + #"[0-9]{10}"# + R)) { m, before in
            has(before, ["사업자", "등록번호"]) && isValidBusinessNumber(digits(m)) ? .businessNumber : nil
        },

        // 카드번호
        Rule(regex: re(L + #"[0-9]{4}([- ])[0-9*]{4}\1[0-9*]{4}\1[0-9*]{4}"# + R)) { _, _ in .cardNumber },
        Rule(regex: re(L + #"[0-9]{4}([- ])[0-9*]{6}\1[0-9*]{5}"# + R)) { _, _ in .cardNumber },
        Rule(regex: re(L + #"[0-9]{15,16}"# + R)) { m, _ in passesLuhn(digits(m)) ? .cardNumber : nil },

        // 전화번호: mobile (separators optional), +82, landline (separators required), (02) 123-4567
        Rule(regex: re(#"\+82[- ]?0?1[016789]([-. ]?)[0-9]{3,4}\1[0-9]{4}"# + R)) { _, _ in .phoneNumber },
        Rule(regex: re(L + #"01[016789]([-. ]?)[0-9]{3,4}\1[0-9]{4}"# + R)) { _, _ in .phoneNumber },
        Rule(regex: re(L + #"0(?:2|[3-6][1-5]|70|50[0-9]?)([-. ])[0-9]{3,4}\1[0-9]{4}"# + R)) { _, _ in .phoneNumber },
        Rule(regex: re(#"\(0(?:2|[3-6][1-5]|70)\) ?[0-9]{3,4}-[0-9]{4}"# + R)) { _, _ in .phoneNumber },

        // 계좌번호 (hyphenated)
        Rule(regex: re(L + #"[0-9]{2,8}(?:-[0-9]{1,8}){1,4}"# + R)) { m, before in
            let groups = m.split(separator: "-").map(String.init)
            guard groups.allSatisfy({ $0.count >= 2 }) else { return nil }
            let total = groups.reduce(0) { $0 + $1.count }
            guard (10...14).contains(total) else { return nil }
            // Dates with a suffix: 2026-12-11-001, 20261211-000123
            if groups.count >= 3, groups[0].count == 4, groups[1].count == 2, groups[2].count == 2,
               isPlausibleYYYYMMDD(digits(groups[0] + groups[1] + groups[2])) { return nil }
            if isPlausibleYYYYMMDD(digits(groups[0])) { return nil }
            if groups.count >= 3 { return .accountNumber }
            return has(before, accountKeywords) ? .accountNumber : nil
        },
        // 계좌번호 (no separators): only after an account keyword
        Rule(regex: re(L + #"[0-9]{10,14}"# + R)) { _, before in
            has(before, accountKeywords) ? .accountNumber : nil
        },
    ]
}

extension BbamaSettings {
    /// `aiExcludedDirs` with `~` expanded and trailing slashes removed (the core also normalizes).
    var aiExcludedDirsExpanded: [String] {
        aiExcludedDirs.compactMap { raw in
            var p = (raw.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
            while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
            return p.hasPrefix("/") ? p : nil
        }
    }
}
