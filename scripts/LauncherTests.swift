import AppKit
import Carbon
import Foundation
import ServiceManagement

private final class TestLoginItem: LoginItemService {
    var status: SMAppService.Status = .notRegistered
    var failRegistration = false

    func register() throws {
        precondition(status == .notRegistered)
        if failRegistration { throw CocoaError(.fileWriteUnknown) }
        status = .enabled
    }

    func unregister() throws {
        precondition(status == .enabled)
        status = .notRegistered
    }
}

private func testGroupedCounts() {
    let cases: [(Int64, String)] = [
        (0, "0"), (7, "7"), (999, "999"), (1_000, "1,000"), (11_733, "11,733"), (123_456, "123,456"),
        (1_234_567, "1,234,567"), (-1_234, "-1,234"), (.max, "9,223,372,036,854,775,807"),
        (.min, "-9,223,372,036,854,775,808"),
    ]
    for (value, expected) in cases {
        precondition(value.groupedString == expected, "\(value) -> \(value.groupedString)")
    }
    precondition(Int(1_308).groupedString == "1,308")
    precondition(String(format: "문서 %@개", Int64(11_733).groupedString) == "문서 11,733개")
}

private func testWebFallback() throws {
    let defaults = WebSearchKeyword.defaults
    // Fallback rows: settings order, 1-based ⌘ numbers, Korean / spaces / & encoded.
    let web = WebSearchFallback.matches(for: "  가나 다&라 ", keywords: defaults)
    precondition(web.map(\.name) == ["네이버", "구글", "유튜브"] && web.map(\.fallbackRank) == [1, 2, 3])
    precondition(web.allSatisfy { URLComponents(url: $0.url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value == "가나 다&라" })
    precondition(WebSearchFallback.matches(for: " ", keywords: defaults).isEmpty)
    var custom = defaults
    custom[0].showInFallback = false
    custom[1].enabled = false
    custom.append(WebSearchKeyword(keyword: "Y", name: "중복", urlTemplate: "https://example.com/?q={query}"))
    custom.append(WebSearchKeyword(keyword: "bad", name: "잘못", urlTemplate: "https://example.com/"))
    custom.append(WebSearchKeyword(keyword: "w", name: "", urlTemplate: "https://ko.wikipedia.org/w/index.php?search={query}"))
    let picked = WebSearchFallback.matches(for: "x", keywords: custom)
    precondition(picked.map(\.name) == ["유튜브", "w"] && picked.map(\.fallbackRank) == [1, 2], "\(picked)")
    let many = (1...12).map { WebSearchKeyword(keyword: "k\($0)", name: "k\($0)", urlTemplate: "https://example.com/?q={query}") }
    precondition(WebSearchFallback.matches(for: "x", keywords: many).count == 9)

    // Placement: on top when nothing matched (AI row right after), none / bottom when there are results.
    let on = WebSearchFallbackSettings()
    let trigger = LauncherRow.aiTrigger(query: "가나다라", providerLabel: "Claude")
    let calc = LauncherRow.instant(.calculator(expression: "12*3", result: "36", score: 2000))
    func ids(_ rows: [LauncherRow]) -> [String] { rows.map(\.id) }
    let top = WebSearchFallback.apply(to: [trigger], query: "가나다라", keywords: defaults, settings: on, hasFilters: false)
    precondition(ids(top) == ["web-search-n", "web-search-g", "web-search-y", "ai-trigger"], "\(ids(top))")
    precondition(WebSearchFallback.apply(to: [], query: "가", keywords: defaults, settings: on, hasFilters: false).count == 3)
    precondition(ids(WebSearchFallback.apply(to: [calc, trigger], query: "12*3", keywords: defaults, settings: on, hasFilters: false)) == ids([calc, trigger]))
    let bottom = WebSearchFallback.apply(to: [calc, trigger], query: "12*3", keywords: defaults,
                                         settings: WebSearchFallbackSettings(showWithResults: true), hasFilters: false)
    precondition(ids(bottom) == ids([calc, trigger]) + ["web-search-n", "web-search-g", "web-search-y"], "\(ids(bottom))")
    if case .webSearch(let last) = bottom.last { precondition(last.fallbackRank == 3) } else { preconditionFailure("bottom rows") }
    for (query, settings, filters) in [(";acc", on, false), (":하트", on, false), ("~/Doc", on, false), ("/tmp", on, false),
                                       ("", on, false), ("가나다라", WebSearchFallbackSettings(enabled: false), false), ("가나다라", on, true)] {
        precondition(WebSearchFallback.apply(to: [], query: query, keywords: defaults, settings: settings, hasFilters: filters).isEmpty, query)
    }
    let typed = LauncherRow.webSearch(WebSearchMatcher.match(query: "n 견적서", keywords: defaults)!)
    precondition(ids(WebSearchFallback.apply(to: [typed, trigger], query: "n 견적서", keywords: defaults, settings: on, hasFilters: false)) == ids([typed, trigger]))

    // ⌘1…⌘9 → Nth fallback row; other modifiers / keys pass through.
    precondition(WebSearchFallback.rowIndex(forNumber: 2, in: top) == 1 && WebSearchFallback.rowIndex(forNumber: 4, in: top) == nil)
    precondition(WebSearchFallback.rowIndex(forNumber: 1, in: [typed]) == nil)
    precondition(WebSearchFallback.shortcutNumber(keyCode: 18, flags: .command) == 1)
    precondition(WebSearchFallback.shortcutNumber(keyCode: 25, flags: [.command, .capsLock]) == 9)
    precondition(WebSearchFallback.shortcutNumber(keyCode: 19, flags: [.command, .shift]) == nil)
    precondition(WebSearchFallback.shortcutNumber(keyCode: 29, flags: .command) == nil)
    precondition(WebSearchFallback.shortcutNumber(keyCode: 18, flags: []) == nil)

    // Row text.
    guard case .webSearch(let first) = top[0], case .webSearch(let second) = top[1], case .webSearch(let tube) = top[2] else {
        preconditionFailure("fallback rows")
    }
    precondition(WebSearchRowText.badge(first, isSelected: true) == "↩" && WebSearchRowText.badge(second, isSelected: false) == "⌘2")
    guard case .webSearch(let typedMatch) = typed else { preconditionFailure("typed row") }
    precondition(WebSearchRowText.badge(typedMatch, isSelected: true) == "웹 ↩")
    precondition(WebSearchFallback.displayDomain(first.url) == "naver.com" && WebSearchFallback.displayDomain(second.url) == "google.com")
    precondition(WebSearchFallback.displayDomain(tube.url) == "youtube.com")
    precondition(WebSearchFallback.displayDomain(URL(string: "https://m.com/?q=1")!) == "m.com")

    // Old settings files (no fallback keys) keep their values and get the defaults; new values round-trip.
    let old = Data(#"{"webSearchKeywords":[{"keyword":"d","name":"다음","urlTemplate":"https://search.daum.net/search?q={query}","enabled":true}],"maxFileSizeMB":7}"#.utf8)
    var decoded = try JSONDecoder().decode(BbamaSettings.self, from: old)
    precondition(decoded.webSearchFallback == WebSearchFallbackSettings() && decoded.maxFileSizeMB == 7)
    precondition(decoded.webSearchKeywords.count == 1 && decoded.webSearchKeywords[0].showInFallback)
    decoded.webSearchFallback = WebSearchFallbackSettings(enabled: false, showWithResults: true)
    decoded.webSearchKeywords[0].showInFallback = false
    let again = try JSONDecoder().decode(BbamaSettings.self, from: JSONEncoder().encode(decoded))
    precondition(again.webSearchFallback == decoded.webSearchFallback && !again.webSearchKeywords[0].showInFallback)
    let junk = Data(#"{"webSearchFallback":{"enabled":"yes","showWithResults":true}}"#.utf8)
    let lenient = try JSONDecoder().decode(BbamaSettings.self, from: junk)
    precondition(lenient.webSearchFallback.enabled && lenient.webSearchFallback.showWithResults)
}

private func testRunningBrowserRule() {
    func url(_ s: String) -> URL { URL(string: s)! }
    precondition(RunningBrowserRule.isWebPage(url("https://example.com/a")) && RunningBrowserRule.isWebPage(url("HTTP://localhost:3000")))
    for s in ["file:///tmp/a.html", "shortcuts://", "x-apple.systempreferences:com.apple.preference.keyboard", "https:///path", "mailto:a@b.c"] {
        precondition(!RunningBrowserRule.isWebPage(url(s)), s)
    }

    let chrome = "com.google.Chrome", safari = "com.apple.Safari", arc = "company.thebrowser.Browser"
    let own = "com.bbama.app", notes = "com.apple.Notes"
    let handlers: Set = [chrome, safari, arc, own]
    func choose(_ preferred: String?, _ def: String?, _ running: [String]) -> String? {
        RunningBrowserRule.choose(preferred: preferred, defaultBrowser: def, running: running,
                                  webHandlers: handlers, excluding: own)
    }
    // 1. Running preferred (bookmark source) wins over a running default.
    precondition(choose(arc, chrome, [notes, chrome, arc]) == arc)
    // 2. Preferred not running → running default browser.
    precondition(choose(arc, chrome, [notes, safari, chrome]) == chrome)
    precondition(choose(nil, "COM.GOOGLE.CHROME", [notes, safari, chrome]) == chrome)
    // 3. Default not running → first running https handler in the given (recency) order.
    precondition(choose(nil, chrome, [notes, arc, safari]) == arc)
    precondition(choose(nil, chrome, [safari, arc]) == safari)
    // bbama itself and non-browsers are never picked, even as preferred / default.
    precondition(choose(own, own, [own, notes]) == nil)
    precondition(choose(nil, chrome, [own, notes, safari]) == safari)
    // 4. Nothing suitable running → nil (caller falls back to the default browser).
    precondition(choose(nil, chrome, [notes]) == nil && choose(nil, nil, []) == nil)

    // Recency: newest-first history, then the remaining apps in launch order; stale and duplicate ids dropped.
    let ordered = RunningBrowserRule.byRecency(running: [notes, chrome, safari, arc],
                                               recentlyActive: [safari, "com.quit.App", notes, safari])
    precondition(ordered == [safari, notes, chrome, arc], "\(ordered)")
    precondition(RunningBrowserRule.byRecency(running: [chrome], recentlyActive: []) == [chrome])
    precondition(choose(nil, "org.mozilla.firefox", ordered) == safari)
}

private func testLaunchAtLogin() throws {
    let suite = "bbama.tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let service = TestLoginItem()
    let login = LaunchAtLogin(service: service, defaults: defaults)
    try login.applyDefaultIfNeeded()
    precondition(login.status == .enabled)
    try login.setEnabled(false)
    try LaunchAtLogin(service: service, defaults: defaults).applyDefaultIfNeeded()
    precondition(login.status == .notRegistered)
    try login.setEnabled(true)
    precondition(login.status == .enabled)

    // A later removal in System Settings must stick even if bbama started out registered.
    for initial in [SMAppService.Status.enabled, .requiresApproval] {
        defaults.removePersistentDomain(forName: suite)
        service.status = initial
        try login.applyDefaultIfNeeded()
        precondition(login.status == initial)
        service.status = .notRegistered
        try login.applyDefaultIfNeeded()
        precondition(login.status == .notRegistered)
    }

    // A transient failure must not consume the first-run default.
    defaults.removePersistentDomain(forName: suite)
    service.failRegistration = true
    do {
        try login.applyDefaultIfNeeded()
        preconditionFailure("Expected login item registration to fail")
    } catch CocoaError.fileWriteUnknown {}
    service.failRegistration = false
    try login.applyDefaultIfNeeded()
    precondition(login.status == .enabled)
}

@MainActor
private final class TestPasteboard: ClipboardPasteboard {
    var changeCount = 0
    var reads = 0
    func readCapture() -> ClipboardCapture {
        reads += 1
        return ClipboardCapture(types: [], text: "private fixture")
    }
    func write(_ entry: ClipboardEntry) -> Bool { false }
}

@main
struct LauncherTests {
    @MainActor static func main() async throws {
        try await runLauncherFeatureTests()
        try testLaunchAtLogin()
        testGroupedCounts()
        try testWebFallback()
        testRunningBrowserRule()
        let text = "café".decomposedStringWithCanonicalMapping + " report"
        let hits = PreviewHighlighter.ranges(of: ["report"], in: text)
        precondition(hits.map { (text as NSString).substring(with: $0) } == ["report"])
        precondition(TextPreviewPolicy.route(path: "/test.hwpx", ext: "hwpx", docId: 4, fileExists: true) == .text(docId: 4))
        precondition(CurrencyQueryParser.parse("1억2천원 usd")?.amount == 120_000_000)
        precondition(CurrencyQueryParser.parse("12.50 usd")?.amount == 12.5)
        let web = WebSearchMatcher.match(query: "g 한글 & #1", keywords: WebSearchKeyword.defaults)!
        precondition(URLComponents(url: web.url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value == "한글 & #1")
        precondition(WebSearchMatcher.match(query: "g", keywords: WebSearchKeyword.defaults) == nil)
        let bad = Data(#"{"customHotkey":{"keyCode":70000,"carbonModifiers":256}}"#.utf8)
        let settings = try JSONDecoder().decode(BbamaSettings.self, from: bad)
        precondition(settings.customHotkey == nil)
        var calls: [String] = []
        let registration = HotkeyConflictCheck.register(releaseProbe: {
            calls.append("release")
            return noErr
        }) { flags in
            calls.append(flags == 0 ? "normal" : "probe")
            return noErr
        }
        precondition(calls == ["probe", "release", "normal"])
        precondition(registration.registered && !registration.exclusive)
        let folder = FileActionTarget(path: FileManager.default.temporaryDirectory.path, isApp: false)
        precondition(FileAction.actions(for: folder, fileExists: true) == [.open, .reveal, .copyPath, .largeType])
        let file = FileActionTarget(path: #filePath, isApp: false)
        precondition(file.canModify && !FileActionTarget(path: file.path, isApp: true).canModify)
        let board = TestPasteboard()
        let store = folder.url.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: store) }
        let monitor = ClipboardMonitor(pasteboard: board, storeURL: store, tracksPreviousApp: false,
                                       sourceApp: { ("test.app", "Test") })
        var opt = ClipboardHistorySettings()
        opt.enabled = true
        opt.maxAgeDays = 1
        opt.excludedBundleIDs = ["test.app"]
        monitor.apply(opt)
        board.changeCount += 1
        monitor.poll()
        precondition(board.reads == 0)
        opt.excludedBundleIDs = []
        monitor.apply(opt)
        board.changeCount += 1
        monitor.poll(now: Date().addingTimeInterval(-172800))
        precondition(monitor.entryCount == 1)
        let restart = ClipboardMonitor(pasteboard: board, storeURL: store, tracksPreviousApp: false)
        restart.apply(opt)
        let stored = try String(contentsOf: store, encoding: .utf8)
        precondition(!stored.contains("private fixture") && restart.entryCount == 0)
        monitor.poll()
        precondition(monitor.entryCount == 0)
        precondition(LauncherDragOut.operationMask(for: .outsideApplication) == .copy)
        precondition(LauncherDragOut.operationMask(for: .withinApplication).isEmpty)
        precondition(!LauncherDragOut.shouldHideAfterDrag(operation: []))
        precondition(!LauncherDragOut.exceedsThreshold(from: .zero, to: NSPoint(x: 3, y: 0)))
        precondition(LauncherDragOut.exceedsThreshold(from: .zero, to: NSPoint(x: 4, y: 0)))
        let dragBoard = NSPasteboard.withUniqueName()
        dragBoard.clearContents()
        defer { dragBoard.releaseGlobally() }
        let sample = LauncherDragOut.draggableURL(forPath: file.path)!.absoluteURL
        let item = NSDraggingItem(pasteboardWriter: sample as NSURL)
        precondition(dragBoard.writeObjects([item.item as! NSPasteboardWriting]))
        let urls = dragBoard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        precondition(urls == [sample])
        print("Launcher regressions passed")
    }
}
