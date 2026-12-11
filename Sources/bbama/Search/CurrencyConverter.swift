import Foundation

// Launcher currency conversion ("100 eur", "$250", "1000엔", "5만원 usd") using Hana Bank's published
// 송금 보낼 때 (outbound remittance) rate. Opt-in because it needs the network: the request only carries
// today's date (never the query or any document data), results are cached for 10 minutes, and typing
// never waits for the network (rows appear once the rates arrive).

// MARK: - Query parsing

/// "<amount> <currency>" typed in the launcher.
struct CurrencyQuery: Equatable, Sendable {
    /// Amount in the source currency (foreign currency, or KRW when `fromKRW`).
    var amount: Double
    /// ISO code of the foreign currency, e.g. "USD".
    var code: String
    /// true for "5만원 usd" (KRW → foreign), false for "100 eur" (foreign → KRW).
    var fromKRW: Bool
}

enum CurrencyQueryParser {
    /// Lower-cased alias → ISO code. Symbols and Korean names included.
    static let aliases: [String: String] = {
        var m: [String: String] = [:]
        let table: [(String, [String])] = [
            ("USD", ["usd", "$", "달러", "미국달러", "미화", "불"]),
            ("EUR", ["eur", "€", "유로"]),
            ("JPY", ["jpy", "¥", "￥", "엔", "엔화", "円"]),
            ("CNY", ["cny", "rmb", "위안", "위안화", "元"]),
            ("GBP", ["gbp", "£", "파운드"]),
            ("HKD", ["hkd", "홍콩달러"]),
            ("TWD", ["twd", "대만달러"]),
            ("SGD", ["sgd", "싱가포르달러"]),
            ("AUD", ["aud", "호주달러"]),
            ("CAD", ["cad", "캐나다달러"]),
            ("NZD", ["nzd", "뉴질랜드달러"]),
            ("CHF", ["chf", "스위스프랑", "프랑"]),
            ("SEK", ["sek", "스웨덴크로나"]),
            ("NOK", ["nok", "노르웨이크로네"]),
            ("DKK", ["dkk", "덴마크크로네"]),
            ("THB", ["thb", "바트"]),
            ("VND", ["vnd"]),
            ("PHP", ["php", "페소"]),
            ("MYR", ["myr", "링깃"]),
            ("IDR", ["idr", "루피아"]),
            ("AED", ["aed", "디르함"]),
        ]
        for (code, names) in table { for n in names { m[n] = code } }
        return m
    }()

    private static let krwWords: Set<String> = ["원", "krw", "₩", "￦", "원화"]

    static func parse(_ raw: String) -> CurrencyQuery? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !s.isEmpty, s.count <= 40, s.contains(where: \.isNumber) else { return nil }
        for c in ["->", "→", "="] {
            s = s.replacingOccurrences(of: c, with: " ")
        }
        let tokens = tokenize(s)
        guard !tokens.isEmpty else { return nil }

        var amount: Double?
        var amountIsKRW = false
        var foreign: String?
        var sawKRWWord = false
        for t in tokens {
            switch t {
            case .number(let v):
                guard amount == nil else { return nil }
                amount = v
            case .word(let w):
                if ["to", "in", "로", "으로"].contains(w) { continue }
                if krwWords.contains(w) {
                    sawKRWWord = true
                    if amount != nil && foreign == nil { amountIsKRW = true }
                    continue
                }
                if let code = aliases[w] {
                    guard foreign == nil else { return nil }
                    foreign = code
                    continue
                }
                if let code = aliasWithSuffix(w) {
                    guard foreign == nil else { return nil }
                    foreign = code
                    continue
                }
                return nil
            }
        }
        guard let amount, amount > 0, let foreign else { return nil }
        // "₩50000 usd" puts the KRW word before the number.
        if sawKRWWord && !amountIsKRW, tokens.first.map({ if case .word(let w) = $0 { return krwWords.contains(w) } else { return false } }) == true {
            amountIsKRW = true
        }
        return CurrencyQuery(amount: amount, code: foreign, fromKRW: amountIsKRW)
    }

    /// "달러로", "유로화" style suffixes.
    private static func aliasWithSuffix(_ w: String) -> String? {
        for suffix in ["으로", "로", "화"] where w.hasSuffix(suffix) {
            if let code = aliases[String(w.dropLast(suffix.count))] { return code }
        }
        return nil
    }

    enum Token: Equatable { case number(Double), word(String) }

    /// Splits "100eur", "$250", "5만원", "1,234.5 usd" into number / word tokens.
    /// Korean units (억/만/천) directly after digits are folded into the number.
    static func tokenize(_ s: String) -> [Token] {
        var out: [Token] = []
        let chars = Array(s)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c.isWhitespace { i += 1; continue }
            if c.isASCII && c.isNumber {
                var total: Double = 0
                var progressed = false
                // number (with Korean unit suffixes): 1억2천만, 5만, 3천, 1,234.56
                while i < chars.count, chars[i].isASCII, chars[i].isNumber {
                    var j = i
                    var digits = ""
                    while j < chars.count, (chars[j].isASCII && chars[j].isNumber) || chars[j] == "," || chars[j] == "." {
                        if chars[j] != "," { digits.append(chars[j]) }
                        j += 1
                    }
                    guard let v = Double(digits) else { return [] }
                    i = j
                    var mult: Double = 1
                    if i < chars.count {
                        switch chars[i] {
                        case "억": mult = 100_000_000
                        case "만": mult = 10_000
                        case "천":
                            mult = 1000
                            if i + 1 < chars.count, chars[i + 1] == "만" { mult = 10_000_000; i += 1 }
                        default: break
                        }
                        if mult != 1 { i += 1 }
                    }
                    total += v * mult
                    progressed = true
                    if mult == 1 { break }
                }
                if progressed { out.append(.number(total)) }
                continue
            }
            if "$€£¥￥₩￦".contains(c) {
                out.append(.word(String(c)))
                i += 1
                continue
            }
            var w = ""
            while i < chars.count, !chars[i].isWhitespace, !(chars[i].isASCII && chars[i].isNumber), !"$€£¥￥₩￦".contains(chars[i]) {
                w.append(chars[i])
                i += 1
            }
            // "5만원" leaves "원" glued to nothing; "1000엔화로" → "엔화로".
            if w.hasPrefix("원") && w.count > 1 {
                out.append(.word("원"))
                w.removeFirst()
            }
            if !w.isEmpty { out.append(.word(w)) }
        }
        return out
    }
}

// MARK: - Hana Bank rate table

struct HanaRate: Equatable, Sendable {
    var code: String
    /// 100 for JPY/VND/IDR (quoted per 100 units), else 1.
    var unit: Double
    /// 송금 보낼 때 (0 when the bank does not quote it).
    var send: Double
    /// 매매기준율
    var base: Double
}

struct HanaRateTable: Equatable, Sendable {
    var rates: [String: HanaRate]
    /// "2026-12-11 15:55"
    var publishedAt: String
    /// 고시 회차, e.g. 450
    var round: Int?
}

enum HanaRateParser {
    static func parse(html: String) -> HanaRateTable? {
        var rates: [String: HanaRate] = [:]
        for chunk in html.components(separatedBy: "<tr").dropFirst() {
            guard let code = firstMatch(#"goFluctuation\('([A-Z]{3})'"#, in: chunk) else { continue }
            let values = allMatches(#"<td class="txtAr">\s*([^<]*?)\s*</td>"#, in: chunk)
                .map { Double($0.replacingOccurrences(of: ",", with: "")) ?? 0 }
            guard values.count >= 8 else { continue }
            let unit: Double = chunk.contains("\(code) (100)") ? 100 : 1
            rates[code] = HanaRate(code: code, unit: unit, send: values[4], base: values[7])
        }
        guard !rates.isEmpty else { return nil }
        var published = ""
        if let range = html.range(of: "고시일시") {
            let tail = String(html[range.upperBound...].prefix(600))
            if let ymd = firstMatches(#"(\d{4})년\s*(\d{1,2})월\s*(\d{1,2})일"#, in: tail),
               let hm = firstMatches(#"(\d{1,2})시\s*(\d{1,2})분"#, in: tail) {
                published = String(format: "%@-%02d-%02d %02d:%02d", ymd[0], Int(ymd[1]) ?? 0, Int(ymd[2]) ?? 0, Int(hm[0]) ?? 0, Int(hm[1]) ?? 0)
            }
        }
        let round = firstMatch(#"\((\d+)회차\)"#, in: html).flatMap { Int($0) }
        return HanaRateTable(rates: rates, publishedAt: published, round: round)
    }

    private static func firstMatches(_ pattern: String, in s: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
        return (1..<m.numberOfRanges).compactMap { Range(m.range(at: $0), in: s).map { String(s[$0]) } }
    }

    private static func firstMatch(_ pattern: String, in s: String) -> String? {
        firstMatches(pattern, in: s)?.first
    }

    private static func allMatches(_ pattern: String, in s: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        return re.matches(in: s, range: NSRange(s.startIndex..., in: s)).compactMap {
            Range($0.range(at: 1), in: s).map { String(s[$0]) }
        }
    }
}

// MARK: - Conversion rows

enum CurrencyRows {
    struct Row: Equatable { var expression: String; var result: String }

    /// Rows for the launcher (first = 송금 보낼 때, second = 매매기준율 for reference).
    static func make(_ q: CurrencyQuery, table: HanaRateTable, fetchedAt: Date?, now: Date = Date()) -> [Row] {
        guard let rate = table.rates[q.code] else { return [] }
        var source = "하나은행"
        if !table.publishedAt.isEmpty { source += " \(table.publishedAt) 고시" }
        if let r = table.round { source += " \(r)회차" }
        if let fetchedAt, now.timeIntervalSince(fetchedAt) > 10 * 60 {
            source += " · \(Int(now.timeIntervalSince(fetchedAt) / 60))분 전에 받은 환율"
        }
        var rows: [Row] = []
        let pairs: [(String, Double)] = rate.send > 0
            ? [("송금 보낼 때", rate.send), ("매매기준율", rate.base)]
            : [("매매기준율 (송금 환율 미고시)", rate.base)]
        for (label, perUnit) in pairs where perUnit > 0 {
            let krwPerOne = perUnit / rate.unit
            let quoted = "\(formatDecimal(perUnit, digits: 2, minDigits: 2))\(rate.unit == 100 ? "/100" : "")"
            if q.fromKRW {
                let foreign = q.amount / krwPerOne
                rows.append(Row(
                    expression: "\(q.code) · \(formatKRW(q.amount))원 ÷ \(quoted) (\(label), \(source))",
                    result: formatDecimal(foreign, digits: 2)
                ))
            } else {
                let krw = (q.amount * krwPerOne).rounded(.toNearestOrAwayFromZero)
                rows.append(Row(
                    expression: "원 · \(formatDecimal(q.amount, digits: 2)) \(q.code) × \(quoted) (\(label), \(source))",
                    result: formatKRW(krw)
                ))
            }
        }
        return rows
    }

    static func formatKRW(_ v: Double) -> String {
        formatDecimal(v.rounded(.toNearestOrAwayFromZero), digits: 0)
    }

    static func formatDecimal(_ v: Double, digits: Int, minDigits: Int = 0) -> String {
        let f = NumberFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.numberStyle = .decimal
        f.usesGroupingSeparator = true
        f.groupingSeparator = ","
        f.minimumFractionDigits = minDigits
        f.maximumFractionDigits = digits
        f.roundingMode = .halfUp
        return f.string(from: NSNumber(value: v)) ?? String(v)
    }
}

// MARK: - Fetching + cache

@MainActor
final class HanaRateService {
    static let shared = HanaRateService()

    static let cacheLifetime: TimeInterval = 10 * 60
    /// Minimum gap between attempts after a failure, so a broken network never turns into a request per keystroke.
    static let retryGap: TimeInterval = 30

    private(set) var table: HanaRateTable?
    private(set) var fetchedAt: Date?
    private(set) var lastError: String?
    private var lastAttempt: Date?
    private var inFlight: Task<Void, Never>?

    var isFresh: Bool {
        guard let fetchedAt else { return false }
        return Date().timeIntervalSince(fetchedAt) < Self.cacheLifetime
    }

    /// Starts a background fetch when the cache is stale. `onUpdate` runs on the main actor after new rates arrive.
    func refreshIfNeeded(onUpdate: @escaping @MainActor () -> Void) {
        guard !isFresh, inFlight == nil else { return }
        if let lastAttempt, Date().timeIntervalSince(lastAttempt) < Self.retryGap { return }
        lastAttempt = Date()
        inFlight = Task { [weak self] in
            let result: Result<HanaRateTable, Error>
            do { result = .success(try await Self.fetch()) } catch { result = .failure(error) }
            guard let self else { return }
            self.inFlight = nil
            switch result {
            case .success(let t):
                self.table = t
                self.fetchedAt = Date()
                self.lastError = nil
                onUpdate()
            case .failure(let e):
                self.lastError = e.localizedDescription
            }
        }
    }

    enum FetchError: LocalizedError {
        case badStatus(Int), unparsable
        var errorDescription: String? {
            switch self {
            case .badStatus(let c): return "하나은행 환율 페이지 응답 오류 (HTTP \(c))"
            case .unparsable: return "하나은행 환율 표를 읽지 못했습니다"
            }
        }
    }

    /// POSTs the same form the public 환율조회 page (kebhana.com → 외환 → 환율조회) uses. Runs off the main actor.
    nonisolated static func fetch(date: Date = Date()) async throws -> HanaRateTable {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Seoul")
        f.dateFormat = "yyyyMMdd"
        let ymd = f.string(from: date)
        f.dateFormat = "yyyy-MM-dd"
        let ymdDash = f.string(from: date)

        var req = URLRequest(url: URL(string: "https://www.kebhana.com/cms/rate/wpfxd651_01i_01.do")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        req.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        req.setValue("https://www.kebhana.com/cms/rate/index.do?contentUrl=/cms/rate/wpfxd651_01i.do", forHTTPHeaderField: "Referer")
        req.setValue("Mozilla/5.0 (Macintosh) bbama", forHTTPHeaderField: "User-Agent")
        let body = "ajax=true&curCd=&tmpInqStrDt=\(ymdDash)&pbldDvCd=3&pbldSqn=&hid_key_data=&inqStrDt=\(ymd)&inqKindCd=1&hid_enc_data=&requestTarget=searchContentDiv"
        req.httpBody = Data(body.utf8)

        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw FetchError.badStatus(http.statusCode)
        }
        let html = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.EUC_KR.rawValue))))
            ?? ""
        guard let table = HanaRateParser.parse(html: html) else { throw FetchError.unparsable }
        return table
    }
}
