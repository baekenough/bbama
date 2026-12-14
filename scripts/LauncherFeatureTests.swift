import AppKit
import Foundation
import SQLite3

@MainActor
func runLauncherFeatureTests() async throws {
    // Never initialize AppState against a real index or user settings.
    guard let path = ProcessInfo.processInfo.environment["BBAMA_TEST_HOME"] else {
        preconditionFailure("Run via scripts/test-launcher.sh")
    }
    let home = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
          URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path == home,
          FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path == home,
          support.deletingLastPathComponent().deletingLastPathComponent().resolvingSymlinksInPath().path == home
    else { preconditionFailure("Run via scripts/test-launcher.sh in an isolated home") }

    let root = URL(fileURLWithPath: home, isDirectory: true)
    try testBookmarkSources(in: root)
    testLauncherCommands()
    try testLocalTools()
    try await testQueryRouting(in: root)
}

private func testBookmarkSources(in root: URL) throws {
    let support = root.appendingPathComponent("Library/Application Support")
    let profile = support.appendingPathComponent("Google/Chrome/Default")
    try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
    let json = #"""
    {"roots":{"bookmark_bar":{"type":"folder","name":"업무","children":[
      {"type":"url","name":"견적서","url":"https://example.org/quote"},
      {"type":"url","name":"invalid","url":"javascript:void(0)"},
      {"type":"url","name":"local","url":"file:///Applications/Example.app"}
    ]}}}
    """#
    try Data(json.utf8).write(to: profile.appendingPathComponent("Bookmarks"))
    let path = profile.appendingPathComponent("History").path
    var db: OpaquePointer?
    precondition(sqlite3_open(path, &db) == SQLITE_OK)
    let sql = """
        CREATE TABLE urls(url TEXT, title TEXT, visit_count INTEGER, last_visit_time INTEGER, hidden INTEGER);
        INSERT INTO urls VALUES ('https://example.org/past','기록',2,123,0);
        INSERT INTO urls VALUES ('https://example.org/hidden','hidden',1,123,1);
        """
    precondition(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    sqlite3_close(db)
    let library = BrowserBookmarkLibrary(appSupport: support.path, safariDir: root.appendingPathComponent("Safari").path)
    var settings = BrowserBookmarkSettings()
    let now = Date()
    func load() -> [BrowserBookmark] {
        library.reload(settings: settings, now: now)
        return library.entries(settings: settings, now: now)
    }
    let bookmarks = load()
    precondition(bookmarks.map(\.title) == ["견적서"])
    precondition(BookmarkMatcher.search("ㄱㅈ", in: bookmarks, limit: 5).first?.title == "견적서")
    precondition(library.sourceInfos().first?.history == .notLoaded)
    settings.includeHistory = true
    precondition(load().map(\.title) == ["견적서", "기록"])
    settings.disabledSourceIDs = [bookmarks[0].sourceID]
    precondition(load().isEmpty)
    settings.disabledSourceIDs = []
    settings.enabled = false
    precondition(load().isEmpty && library.sourceInfos().isEmpty)
    settings.enabled = true
    settings.includeHistory = false
    precondition(load() == bookmarks)
}

@MainActor
private func testLauncherCommands() {
    let env = LauncherCommandEnvironment(toggleValues: [:])
    precondition(LauncherCommandRegistry.providers.count == 3)
    let saved = SystemCommandProvider.environment
    defer { SystemCommandProvider.environment = saved }
    SystemCommandProvider.environment = SystemCommandEnvironment(
        ejectableVolumes: { [] }, trashItemCount: { 1 }, isDarkMode: { false }, isAccessibilityTrusted: { false })
    for word in ["재시작", "시스템 종료", "로그아웃", "휴지통 비우기"] {
        let command = SystemCommandProvider.commandGroups(for: word, env: env).first?.commands.first
        precondition(command?.confirmText != nil, word)
    }
    let disabled = LauncherCommandEnvironment(toggleValues: ["systemCommands": false])
    precondition(SystemCommandProvider.commandGroups(for: "잠금", env: disabled).isEmpty)
    let gate = LauncherCommandArming()
    let now = Date()
    func press(_ alternate: Bool, _ seconds: Double, keyboard: Bool = true) -> Bool {
        gate.shouldRun(id: "test", alternate: alternate, query: "q", canConfirm: keyboard, now: now.addingTimeInterval(seconds))
    }
    precondition(!press(false, 0) && !press(false, 1, keyboard: false))
    precondition(!press(true, 2) && !press(true, 8) && press(true, 9))
    precondition(!press(true, 10))
    gate.reset()
    precondition(!press(true, 11))

    let chrome = RunningAppInfo(pid: 10, name: "Google Chrome", bundleID: "com.google.Chrome", bundlePath: nil)
    precondition(RunningAppCommandProvider.names(for: chrome).contains("크롬"))
    precondition(!LiveRunningAppController.isListable(bundleID: "com.apple.Finder", pid: 10, ownPID: 20,
                                                       ownBundleID: nil, policyProhibited: false))
    precondition(!LiveRunningAppController.isListable(bundleID: nil, pid: 20, ownPID: 20, ownBundleID: nil, policyProhibited: false))

    let shortcuts = CLIShortcutsRunner.parseList("번역 (00000000-0000-0000-0000-000000000001)\n번역 영어")
    precondition(shortcuts.count == 2 && shortcuts[0].identifier != nil)
    precondition(AppleShortcutsProvider.ranked("번역 영어", shortcuts).first?.shortcut == shortcuts[1])
    precondition(AppleShortcutsProvider.ranked("번역 영어 안녕", shortcuts).first?.input == "안녕")
    let catalog = ShortcutsCatalog()
    var updated = false
    struct EmptyCatalog: ShortcutsRunning {
        func list() async -> [ShortcutInfo]? { [] }
        func run(_ shortcut: ShortcutInfo, input: String?) async -> ShortcutRunResult { preconditionFailure() }
    }
    catalog.runner = EmptyCatalog()
    catalog.refreshIfStale { updated = true }
    catalog.finish([], at: now)
    precondition(updated)
}

private func testLocalTools() throws {
    let snippet = Snippet(keyword: ";acc", text: "a{cursor}{clipboard}")
    let expanded = SnippetPlaceholders.expand(snippet.text, clipboard: "한글")
    precondition(expanded.text == "a한글" && expanded.cursorOffsetFromEnd == 2)
    precondition(SnippetMatch.rows(for: [snippet], searchText: "acc", clipboardText: nil).first?.snippet == snippet)
    precondition(SnippetAutoExpand.match(buffer: ";acc ", snippets: [snippet], trigger: .space)?.deleteCount == 5)
    var settings = SnippetSettings()
    precondition(!settings.autoExpand)
    settings.autoExpand = true
    precondition(!SnippetExpansionGate.allows(settings: settings, accessibilityTrusted: true, secureInput: true,
                                              frontBundleID: "test", ownBundleID: "bbama"))
    precondition(EmojiCatalog.all.count == EmojiTableData.count)
    precondition(EmojiSearch.search("하트").contains { $0.emoji == "❤️" })
    precondition(EmojiQuery.parse("10:30") == nil)
    precondition(CharCountQuery.parse("wc a  ") == .text("a  "))
    let counts = CharCountStats("한 👨‍👩‍👧\n글".decomposedStringWithCanonicalMapping)
    precondition(counts.withSpaces == 5 && counts.withoutSpaces == 3 && counts.lines == 2)
    precondition(CharCountStats(String(repeating: "a", count: 1234)).rows(source: nil)[0].result == "1,234")
    precondition(LargeTypeText.choose(selection: " text ", row: "row", query: "q") == "text")
    precondition(LargeTypeText.readable("01012345678") == "010\u{a0}1234\u{a0}5678")
    let parcel = ParcelTracking.parse("택배 6894-1234-5678", detectBare: false)!
    precondition(ParcelTracking.matches(for: parcel, preferredID: "cj").first?.url.host == "trace.cjlogistics.com")
    for number in ["010-1234-5678", "123-45-67890", "900101-1234567", "110-123-456789"] {
        precondition(ParcelTracking.parse(number, detectBare: true) == nil)
    }
    precondition(SpellCheckQuery.parse("맞춤법")?.engine(for: .naver) == .local)
    precondition(SpellCheckQuery.parse("맞춤법 글")?.engine(for: .naver) == .naver)
    let fixture = #"{"message":{"result":{"notag_html":"가 나","origin_html":"<span class='x'>가나</span>","html":"<em class='green_text'>가 나</em>"}}}"#
    let spell = try NaverSpellerParser.parse(Data(fixture.utf8), original: "가나")
    precondition(SpellCheckRows.make(spell, fromClipboard: false).map(\.value) == ["가 나"])
    for text in [".pdf", "보고 EXT:hwp", ".7z"] { precondition(!WebSearchFallback.isEligible(text)) }
    precondition(WebSearchFallback.isEligible("a.pdf") && WebSearchFallback.isEligible(".5"))
}

@MainActor
private func testQueryRouting(in root: URL) async throws {
    let state = AppState()
    precondition(state.core != nil)
    state.settingsStore.settings.launcherCommands = ["shortcuts": false, "quitApps": false]
    defer { state.onLauncherClosed() }
    func waitFor(_ label: String, _ predicate: () -> Bool) async throws {
        for _ in 0..<200 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        preconditionFailure("Timed out on \(label), got \(state.rows.map(\.id))")
    }

    state.onQueryChanged("bm 견적")
    try await waitFor("bookmark") { state.rows.first?.id.hasPrefix("bookmark-") == true }
    state.onQueryChanged("bm unmatched")
    precondition(state.isUtilityQuery && state.rows.isEmpty)
    state.onQueryChanged("wc 글자")
    precondition(state.rows.first?.largeTypeText == "2" && state.isUtilityQuery)
    state.onQueryChanged(":하트")
    precondition(state.rows.first?.id.hasPrefix("emoji-") == true)
    let folder = root.appendingPathComponent("folder")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data().write(to: folder.appendingPathComponent("견적서.txt"))
    state.onQueryChanged("~/folder/ㄱㅈ")
    try await waitFor("folder") { state.rows.first?.filePath?.hasSuffix("/견적서.txt") == true }
    precondition(state.rows.first?.documentId == nil)
    state.onQueryChanged("wc other")
    precondition(FolderBrowseStore.shared.activeDirectory == nil)

    let service = SpellCheckService.shared
    service.debounce = 60
    state.onQueryChanged("맞춤법 테스트")
    precondition(state.isUtilityQuery && state.rows.isEmpty)
    state.onQueryChanged("재시작")
    try await waitFor("restart command") { state.rows.first?.id == "command-system-restart" }
    let gate = LauncherCommandArming.shared
    precondition(!gate.shouldRun(id: "system-restart", alternate: false, query: state.query))
    state.moveSelection(1)
    precondition(gate.armed == nil)
    for (query, result) in [("dkssud", "안녕"), ("1200mm", "120 cm")] {
        state.onQueryChanged(query)
        try await waitFor(query) { state.rows.first?.largeTypeText == result }
    }
    state.onQueryChanged("택배 6894-1234-5678")
    try await waitFor("parcel") { state.rows.first?.id == "web-search-parcel-cj" }
    state.onQueryChanged("689412345678")
    try await waitFor("bare waybill before AI") { state.rows.first?.id == "web-search-parcel-cj" }
    state.onQueryChanged("가나다라")
    try await waitFor("fallback") { state.rows.first?.id == "web-search-n" }
    state.onQueryChanged(".pdf")
    try await waitFor("extension filter") { !state.rows.isEmpty }
    precondition(!state.rows.contains { $0.id.hasPrefix("web-search-") })
    state.onLauncherClosed()
    precondition(state.rows.isEmpty && state.query.isEmpty)
}
