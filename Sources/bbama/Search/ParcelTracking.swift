import Foundation

/// A Korean parcel carrier with its official tracking page. Only links are built; nothing is fetched or scraped.
struct ParcelCarrier: Equatable, Hashable, Identifiable, Sendable {
    let id: String
    let name: String
    /// Official tracking URL with a `{number}` placeholder (digits, or a UPU S10 id for international mail).
    let urlTemplate: String
    /// Digit counts the carrier issues (domestic carriers only; international mail uses the S10 format).
    let lengths: Set<Int>

    func url(for number: String) -> URL? {
        URL(string: urlTemplate.replacingOccurrences(of: "{number}", with: number))
    }

    // Tracking pages checked on 2026-12-14 (each answers a GET with the number in the query or path).
    static let cj = ParcelCarrier(id: "cj", name: "CJ대한통운",
        urlTemplate: "https://trace.cjlogistics.com/next/tracking.html?wblNo={number}", lengths: [10, 12])
    static let lotte = ParcelCarrier(id: "lotte", name: "롯데택배",
        urlTemplate: "https://www.lotteglogis.com/home/reservation/tracking/invoiceView?InvNo={number}", lengths: [10, 12, 13])
    static let hanjin = ParcelCarrier(id: "hanjin", name: "한진택배",
        urlTemplate: "https://www.hanjin.com/kor/CMS/DeliveryMgr/WaybillResult.do?mCode=MN038&schLang=KR&wblnumText2={number}", lengths: [10, 12, 14])
    static let epost = ParcelCarrier(id: "epost", name: "우체국택배",
        urlTemplate: "https://service.epost.go.kr/trace.RetrieveDomRigiTraceList.comm?sid1={number}", lengths: [13])
    static let logen = ParcelCarrier(id: "logen", name: "로젠택배",
        urlTemplate: "https://www.ilogen.com/web/personal/trace/{number}", lengths: [11])
    static let gsPostbox = ParcelCarrier(id: "gspostbox", name: "GS Postbox 편의점택배",
        urlTemplate: "https://www.cvsnet.co.kr/invoice/tracking.do?invoice_no={number}", lengths: [12])
    static let kdexp = ParcelCarrier(id: "kdexp", name: "경동택배",
        urlTemplate: "https://kdexp.com/service/delivery/etc/delivery.do?barcode={number}", lengths: [10])
    static let daesin = ParcelCarrier(id: "daesin", name: "대신택배",
        urlTemplate: "https://www.ds3211.co.kr/freight/internalFreightSearch.ht?billno={number}", lengths: [13])
    static let hdexp = ParcelCarrier(id: "hdexp", name: "합동택배",
        urlTemplate: "https://hdexp.co.kr/basic_delivery.hd?barcode={number}", lengths: [])
    static let epostIntl = ParcelCarrier(id: "epost-intl", name: "우체국 국제우편(EMS)",
        urlTemplate: "https://service.epost.go.kr/trace.RetrieveEmsRigiTraceList.comm?POST_CODE={number}", lengths: [])

    /// Domestic carriers in the default order (most common first).
    static let domestic: [ParcelCarrier] = [cj, lotte, hanjin, epost, logen, gsPostbox, kdexp, daesin, hdexp]
    static let all: [ParcelCarrier] = domestic + [epostIntl]
}

/// Launcher settings for tracking-number rows.
struct ParcelTrackingSettings: Codable, Equatable, Sendable {
    /// Offer tracking rows for a bare 10–14 digit number (no `택배` prefix). Rows go below other results.
    var detectBareNumbers: Bool = true
    /// Carrier listed first whenever it can issue the number ("" = default order).
    var preferredCarrierID: String = ""

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        detectBareNumbers = (try? c.decodeIfPresent(Bool.self, forKey: .detectBareNumbers)) ?? true
        preferredCarrierID = (try? c.decodeIfPresent(String.self, forKey: .preferredCarrierID)) ?? ""
    }
}

/// A launcher query recognised as a tracking number.
struct ParcelQuery: Equatable, Sendable {
    /// Digits only (hyphens/spaces removed), or an upper-cased UPU S10 id such as `EE123456789KR`.
    let number: String
    /// True when the user typed a `택배`/`송장`/`배송조회` prefix.
    let explicit: Bool
    var isInternational: Bool { number.first?.isLetter == true }
}

enum ParcelTracking {
    static let prefixes = ["택배", "송장", "배송조회"]

    /// Recognises `택배 6894-1234-5678` (any carrier, any 8–16 digits or S10 id) and, when `detectBare` is on,
    /// a bare number that looks like a waybill: 10–14 digits, optionally grouped by hyphens/spaces.
    /// Bare numbers that look like a phone number (leading 0), 사업자등록번호 (3-2-5), 주민등록번호 (6-7),
    /// a bank account (a group of 6+ digits) or a Korean product barcode (13 digits starting 880) are ignored.
    static func parse(_ query: String, detectBare: Bool) -> ParcelQuery? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 40 else { return nil }

        for prefix in prefixes where trimmed.hasPrefix(prefix) {
            let rest = trimmed.dropFirst(prefix.count)
            guard let first = rest.first, first.isWhitespace || first == ":" else { continue }
            let body = rest.drop { $0.isWhitespace || $0 == ":" }
            if let s10 = s10Number(String(body)) { return ParcelQuery(number: s10, explicit: true) }
            guard let digits = groupedDigits(String(body)), (8...16).contains(digits.joined().count) else { return nil }
            return ParcelQuery(number: digits.joined(), explicit: true)
        }

        guard detectBare, let groups = groupedDigits(trimmed) else { return nil }
        let number = groups.joined()
        guard (10...14).contains(number.count) else { return nil }
        if number.hasPrefix("0") { return nil }                                   // 010-…, 02-…, 1588 is too short anyway
        let lengths = groups.map(\.count)
        if lengths == [3, 2, 5] || lengths == [6, 7] { return nil }               // 사업자등록번호, 주민등록번호
        if lengths.contains(where: { $0 >= 6 }) && groups.count > 1 { return nil } // 110-123-456789 style accounts
        if number.count == 13 && number.hasPrefix("880") { return nil }           // GS1 Korea product barcode
        return ParcelQuery(number: number, explicit: false)
    }

    /// Carriers to offer, best guesses first. The preferred carrier leads whenever it issues this length.
    /// With an explicit prefix every domestic carrier is listed (matching lengths first), since lengths overlap.
    static func carriers(for query: ParcelQuery, preferredID: String) -> [ParcelCarrier] {
        if query.isInternational { return [ParcelCarrier.epostIntl] }
        let length = query.number.count
        let matching = ParcelCarrier.domestic.filter { $0.lengths.contains(length) }
        var ordered: [ParcelCarrier]
        if query.explicit {
            ordered = matching + ParcelCarrier.domestic.filter { !$0.lengths.contains(length) }
        } else {
            ordered = matching
        }
        if let idx = ordered.firstIndex(where: { $0.id == preferredID }), matching.contains(ordered[idx]) || query.explicit {
            ordered.insert(ordered.remove(at: idx), at: 0)
        }
        return ordered
    }

    /// Launcher rows, reusing the web-search row (Enter opens the carrier's official page in the browser).
    static func matches(for query: ParcelQuery, preferredID: String) -> [WebSearchMatch] {
        carriers(for: query, preferredID: preferredID).compactMap { carrier in
            guard let url = carrier.url(for: query.number) else { return nil }
            return WebSearchMatch(keyword: "parcel-\(carrier.id)", name: "\(carrier.name) 배송조회", text: display(query.number), url: url)
        }
    }

    /// 123456789012 -> 1234-5678-9012 for readability (S10 ids unchanged).
    static func display(_ number: String) -> String {
        guard number.allSatisfy(\.isASCIIDigit), number.count >= 10 else { return number }
        var out = ""
        for (i, ch) in number.enumerated() {
            if i > 0 && i % 4 == 0 { out.append("-") }
            out.append(ch)
        }
        return out
    }

    /// Digit groups separated by single hyphens or spaces ("6894-1234-5678" -> ["6894","1234","5678"]), or nil.
    private static func groupedDigits(_ s: String) -> [String]? {
        let groups = s.split(whereSeparator: { $0 == "-" || $0 == " " }).map(String.init)
        guard !groups.isEmpty, groups.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCIIDigit) }) else { return nil }
        // Reject doubled separators / leading or trailing separators ("12--34", "-1234").
        guard s.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "-" || $0 == " " }).count == groups.count else { return nil }
        return groups
    }

    /// UPU S10 international item id: 2 letters + 9 digits + 2-letter country code, e.g. EE123456789KR.
    private static func s10Number(_ s: String) -> String? {
        let u = s.replacingOccurrences(of: " ", with: "").uppercased()
        let chars = Array(u)
        guard chars.count == 13,
              chars[0...1].allSatisfy({ $0.isASCII && $0.isLetter }),
              chars[2...10].allSatisfy(\.isASCIIDigit),
              chars[11...12].allSatisfy({ $0.isASCII && $0.isLetter }) else { return nil }
        return u
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
