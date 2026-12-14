import AppKit
import Foundation

/// Runs spell checks for the launcher: waits for the user to stop typing, never blocks typing,
/// caches results, and reports back on the main actor so the launcher can rebuild its rows.
@MainActor
final class SpellCheckService {
    static let shared = SpellCheckService()

    enum State: Equatable {
        case checking
        case done(SpellCheckResult)
        case failed(String)
    }

    private struct Key: Hashable { var engine: SpellCheckEngine; var text: String }

    private var cache: [Key: SpellCheckResult] = [:]
    private var cacheOrder: [Key] = []
    private static let cacheLimit = 40
    private var lastFailure: (key: Key, message: String)?
    private var pending: (key: Key, task: Task<Void, Never>)?

    /// Engines are injectable for tests.
    var naver = NaverSpellerClient()
    var local: (String) async -> SpellCheckResult = { text in LocalSpellChecker.check(text) }
    var debounce: TimeInterval = SpellCheckLimits.debounce

    /// Returns the current state for `text` and, when needed, schedules a check that calls `onUpdate`
    /// after the debounce once it finishes. A newer request cancels the older one.
    func state(for text: String, engine: SpellCheckEngine, onUpdate: @escaping @MainActor () -> Void) -> State? {
        guard engine != .off else { return nil }
        let (clamped, truncated) = SpellCheckLimits.clamp(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !clamped.isEmpty else { return nil }
        let key = Key(engine: engine, text: clamped)
        if pending?.key != key { cancelPending() }
        if var hit = cache[key] {
            hit.truncated = truncated
            return .done(hit)
        }
        if let lastFailure, lastFailure.key == key { return .failed(lastFailure.message) }
        if pending?.key == key { return .checking }

        let delay = debounce
        let task = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard !Task.isCancelled, let self else { return }
            let outcome: Result<SpellCheckResult, Error>
            switch engine {
            case .naver:
                do { outcome = .success(try await self.naver.check(clamped)) } catch { outcome = .failure(error) }
            case .local:
                outcome = .success(await self.local(clamped))
            case .off:
                return
            }
            guard !Task.isCancelled else { return }
            if self.pending?.key == key { self.pending = nil }
            switch outcome {
            case .success(let r):
                self.store(r, for: key)
                self.lastFailure = nil
            case .failure(let e):
                self.lastFailure = (key, e.localizedDescription)
            }
            onUpdate()
        }
        pending = (key, task)
        return .checking
    }

    /// Stop waiting (e.g. the query no longer asks for a spell check).
    func cancelPending() {
        pending?.task.cancel()
        pending = nil
    }

    func clearCache() {
        cancelPending()
        cache.removeAll()
        cacheOrder.removeAll()
        lastFailure = nil
    }

    private func store(_ r: SpellCheckResult, for key: Key) {
        var r = r
        r.truncated = false
        cache[key] = r
        cacheOrder.removeAll { $0 == key }
        cacheOrder.append(key)
        while cacheOrder.count > Self.cacheLimit {
            cache.removeValue(forKey: cacheOrder.removeFirst())
        }
    }
}

/// Naver's web spell checker (search "맞춤법 검사기" on naver.com). There is no official API: the search page
/// embeds a short-lived `passportKey` that the speller endpoint requires, so the key is read from that page,
/// reused, and fetched again once when Naver answers "유효한 키가 아닙니다".
actor NaverSpellerClient {
    static let searchPageURL = URL(string: "https://search.naver.com/search.naver?where=nexearch&query=%EB%A7%9E%EC%B6%A4%EB%B2%95%EA%B2%80%EC%82%AC%EA%B8%B0")!
    static let endpoint = "https://m.search.naver.com/p/csearch/ocontent/util/SpellerProxy"
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0 Safari/537.36"
    static let keyLifetime: TimeInterval = 60 * 60

    typealias Fetch = @Sendable (URLRequest) async throws -> (Data, Int)

    private var key: String?
    private var keyFetchedAt: Date?
    private let fetch: Fetch

    init(fetch: @escaping Fetch = NaverSpellerClient.urlSessionFetch) {
        self.fetch = fetch
    }

    static let urlSessionFetch: Fetch = { request in
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = SpellCheckLimits.timeout
        config.timeoutIntervalForResource = SpellCheckLimits.timeout
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    func check(_ text: String) async throws -> SpellCheckResult {
        do {
            return try await check(text, key: try await currentKey(forceRefresh: false))
        } catch NaverSpellerError.invalidKey {
            return try await check(text, key: try await currentKey(forceRefresh: true))
        }
    }

    static func request(text: String, key: String) -> URLRequest {
        let url = URL(string: "\(endpoint)?passportKey=\(key)&where=nexearch&color_blindness=0&q=\(NaverSpellerParser.percentEncode(text))")!
        var req = URLRequest(url: url, timeoutInterval: SpellCheckLimits.timeout)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("https://search.naver.com/", forHTTPHeaderField: "Referer")
        return req
    }

    private func check(_ text: String, key: String) async throws -> SpellCheckResult {
        let (data, status) = try await fetch(Self.request(text: text, key: key))
        guard status == 200 else { throw NaverSpellerError.badStatus(status) }
        return try NaverSpellerParser.parse(data, original: text)
    }

    private func currentKey(forceRefresh: Bool) async throws -> String {
        if !forceRefresh, let key, let keyFetchedAt, Date().timeIntervalSince(keyFetchedAt) < Self.keyLifetime {
            return key
        }
        var req = URLRequest(url: Self.searchPageURL, timeoutInterval: SpellCheckLimits.timeout)
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        let (data, status) = try await fetch(req)
        guard status == 200 else { throw NaverSpellerError.badStatus(status) }
        guard let html = String(data: data, encoding: .utf8),
              let found = NaverSpellerParser.passportKey(inSearchPage: html) else { throw NaverSpellerError.keyNotFound }
        key = found
        keyFetchedAt = Date()
        return found
    }
}

/// macOS built-in spell checker with the Korean dictionary. Fully offline; it flags misspelled words
/// (e.g. 됬다 → 됐다) but does not check spacing or grammar.
enum LocalSpellChecker {
    @MainActor
    static func check(_ text: String) -> SpellCheckResult {
        let checker = NSSpellChecker.shared
        let ns = text as NSString
        var fixes: [(range: NSRange, suggestion: String?)] = []
        var start = 0
        while start < ns.length && fixes.count < 50 {
            let r = checker.checkSpelling(of: text, startingAt: start, language: "ko", wrap: false,
                                          inSpellDocumentWithTag: 0, wordCount: nil)
            guard r.location != NSNotFound, r.length > 0, r.location >= start else { break }
            let guess = checker.correction(forWordRange: r, in: text, language: "ko", inSpellDocumentWithTag: 0)
                ?? checker.guesses(forWordRange: r, in: text, language: "ko", inSpellDocumentWithTag: 0)?.first
            fixes.append((r, guess))
            start = NSMaxRange(r)
        }
        return LocalSpellResultBuilder.build(original: text, fixes: fixes)
    }
}
