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
    try testPhysicalWatchRoots(in: root)
    try testBookmarkSources(in: root)
    testLauncherCommands()
    try testLocalTools()
    try await testQueryRouting(in: root)
    testAppLocations()
    try await testAppSearchFolders(in: root)
}

private func foundApp(_ path: String, _ bundleID: String = "") -> FoundApp {
    let name = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
    return FoundApp(name: name, localizedName: nil, path: path, bundleID: bundleID, key: path)
}

/// Location rules on made-up paths, so they hold for any user's layout and not just this Mac's.
private func testAppLocations() {
    let home = "/Users/alice"
    let shown = [
        "/Users/alice/Downloads/Tool.app", "/Users/alice/Desktop/새 폴더/도구.app", "/Users/alice/dev/My.app",
        "/Users/Shared/Games/Game.app", "/Volumes/Work SSD/Apps/Editor.app", "/Volumes/Disk/Library.app",
        "/Applications/Vendor/Suite 2026/Deep.app", "/opt/homebrew/Cellar/emacs/30.1/Emacs.app",
        // Build-output folder names match whole and case-sensitively only.
        "/Users/alice/Apps/Builder.app", "/Users/alice/buildings/Plan.app", "/Users/alice/Build/Tool.app",
        "/Users/alice/Targets/Aim.app", "/Users/alice/distro/Tool.app", "/Users/alice/outdoor/Map.app",
    ]
    for path in shown { precondition(AppDiscovery.isLaunchable(path: path, home: home), path) }
    let hidden = [
        "/System/Library/CoreServices/Dock.app", "/Library/Vendor/Agent.app", "/private/tmp/Tool.app",
        "/Users/alice/Library/Application Support/Vendor/autoupdate/Tool.app",
        "/Users/bob/Library/Vendor/Tool.app", "/Users/alice/.Trash/Tool.app",
        "/Applications/Editor.app/Contents/Helpers/Crash.app", "/Users/alice/x/node_modules/electron/dist/Electron.app",
        "/opt/homebrew/Cellar/python/Python.framework/Versions/3/Resources/Python.app",
        "/Volumes/Old Mac/System/Applications/Mail.app", "/Volumes/Old Mac/Library/Vendor/Agent.app",
        "/Volumes/Old Mac/Users/alice/Library/Vendor/Tool.app", "/Volumes/TM/Backups.backupdb/Mac/Tool.app",
        "/Users/alice/Downloads/Tool.dmg", "relative/Tool.app",
        // Build outputs Spotlight indexes on a developer's Mac.
        "/Users/alice/workspace/projects/bbama/dist/bbama.app",
        "/Users/alice/workspace/projects/madang/app/src-tauri/target/release/bundle/macos/madang.app",
        "/Users/alice/dev/Tool/build/Release/Tool.app", "/Users/alice/dev/Tool/DerivedData/Build/Products/Debug/Tool.app",
        "/Users/alice/dev/forge-app/out/App-darwin-arm64/App.app",
    ]
    for path in hidden { precondition(!AppDiscovery.isLaunchable(path: path, home: home), path) }
    // A home folder outside /Users (external disk, managed Mac).
    precondition(!AppDiscovery.isLaunchable(path: "/Volumes/Homes/alice/Library/X/Tool.app", home: "/Volumes/Homes/alice"))

    // The apps listed before this feature stay first, in the same order, duplicates included.
    let standard = [foundApp("/Applications/B.app", "b"), foundApp("/Applications/A.app", "a"),
                    foundApp("/Applications/Old/B.app", "b")]
    let merged = AppDiscovery.merge(
        standard: standard,
        system: [foundApp(AppDiscovery.finderPath, "finder"), foundApp("/System/x/A.app", "a")],
        registered: [foundApp("/Games/G.app", "engine"), foundApp("/Games/H.app", "engine"),
                     foundApp("/Applications/A.app", "a"), foundApp("/Games/A.app", "a")],
        discovered: [foundApp("/Users/alice/z/deep/New.app", "new"), foundApp("/Users/alice/New.app", "new"),
                     foundApp("/Users/alice/Downloads/A.app", "a"), foundApp("/Games/G.app", "engine"),
                     foundApp("/Users/alice/NoID.app"), foundApp("/Users/alice/NoID2.app"),
                     foundApp("/Library/Agent.app", "agent")],
        home: home
    ).map(\.path)
    precondition(merged == standard.map(\.path) + [
        AppDiscovery.finderPath, "/Games/G.app", "/Games/H.app", "/Games/A.app",
        "/Users/alice/New.app", "/Users/alice/NoID.app", "/Users/alice/NoID2.app",
    ], "\(merged)")

    // A discovered copy without a bundle id is dropped when an app of the same name is already listed.
    let named = AppDiscovery.merge(
        standard: [foundApp("/Applications/bbama.app", "com.example.bbama")], system: [], registered: [],
        discovered: [foundApp("/Users/alice/Downloads/Bbama.app"), foundApp("/Users/alice/Tools/Fresh.app"),
                     foundApp("/Users/alice/Tools/deep/fresh.app")],
        home: home
    ).map(\.path)
    precondition(named == ["/Applications/bbama.app", "/Users/alice/Tools/Fresh.app"], "\(named)")

    for value: Any in [true, 1, "1", "YES", "true"] { precondition(AppDiscovery.isTrue(value)) }
    for value: Any? in [nil, false, 0, "0", "NO"] { precondition(!AppDiscovery.isTrue(value)) }
}

@MainActor
private func testAppSearchFolders(in root: URL) async throws {
    let fm = FileManager.default
    let folder = root.appendingPathComponent("app-search")
    func makeApp(_ relative: String, background: Bool = false) throws -> String {
        let app = folder.appendingPathComponent(relative)
        let contents = app.appendingPathComponent("Contents")
        try fm.createDirectory(at: contents, withIntermediateDirectories: true)
        var info: [String: Any] = ["CFBundleIdentifier": "test.\(app.lastPathComponent)", "CFBundlePackageType": "APPL"]
        if background { info["LSBackgroundOnly"] = "1" }
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        return app.path
    }
    let top = try makeApp("games/Top.app")
    let deep = try makeApp("games/a/b/c/Deep.app")
    _ = try makeApp("games/a/b/c/d/TooDeep.app")
    _ = try makeApp("games/Agent.app", background: true)
    _ = try makeApp("games/Top.app/Contents/Helpers/Nested.app")
    _ = try makeApp("games/.hidden/Hidden.app")
    let games = folder.appendingPathComponent("games").path
    let found = AppDiscovery.apps(inFolders: [games, folder.path + "/missing"])
    precondition(found.map(\.path) == [top, deep], "\(found.map(\.path))")
    precondition(found.first?.bundleID == "test.Top.app")
    precondition(AppDiscovery.apps(inFolders: [top]).map(\.path) == [top])

    // Old settings files have no app folders; a damaged value must not reset the other settings.
    func decode(_ json: String) throws -> BbamaSettings {
        try JSONDecoder().decode(BbamaSettings.self, from: Data(json.utf8))
    }
    let old = try decode(#"{"maxFileSizeMB": 7}"#)
    precondition(old.appSearchDirs.isEmpty && old.maxFileSizeMB == 7)
    let damaged = try decode(#"{"maxFileSizeMB": 7, "appSearchDirs": "x"}"#)
    precondition(damaged.appSearchDirs.isEmpty && damaged.maxFileSizeMB == 7)
    var settings = BbamaSettings()
    settings.appSearchDirs = [games]
    let restored = try JSONDecoder().decode(BbamaSettings.self, from: JSONEncoder().encode(settings))
    precondition(restored == settings)

    func wait(_ what: String, until done: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !done() {
            precondition(ContinuousClock.now < deadline, "timed out: \(what)")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    // Spotlight turned off (no results): the standard folders and Finder still work.
    let offline = AppBundleScanner(home: root.path, discover: { [] })
    await offline.refreshIfNeeded()
    precondition(offline.apps.contains { $0.bundle_id == "com.apple.finder" && $0.path == AppDiscovery.finderPath })
    let before = offline.apps.map(\.path)
    offline.setRegisteredFolders([games])
    try await wait("added folder") { offline.apps.contains { $0.path == deep } }
    precondition(Array(offline.apps.map(\.path).prefix(before.count)) == before)
    offline.setRegisteredFolders([])
    try await wait("removed folder") { offline.apps.map(\.path) == before }

    // A stuck Spotlight must not delay the app list.
    let gate = DispatchSemaphore(value: 0)
    let slow = AppBundleScanner(home: root.path, discover: {
        gate.wait()
        return [foundApp("/Users/alice/Downloads/Late.app", "late")]
    })
    await slow.refreshIfNeeded()
    precondition(slow.apps.map(\.path) == before)
    gate.signal()
    try await wait("late result") { slow.apps.last?.path == "/Users/alice/Downloads/Late.app" }
    precondition(Array(slow.apps.map(\.path).dropLast()) == before)
}

private func testPhysicalWatchRoots(in root: URL) throws {
    let fm = FileManager.default
    let real = root.appendingPathComponent("watch-source")
    let link = root.appendingPathComponent("linked-home")
    try fm.createDirectory(at: real, withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: link, withDestinationURL: real)
    let physical = IndexingCoordinator.physicalRoot(real.path)
    var settings = BbamaSettings()
    func mapped(_ path: String) -> String? {
        IndexingCoordinator.indexPath(forEvent: path, homePath: link.path,
                                      settings: settings, allowedExts: ["txt"])
    }
    // Only the root exists. Deletions must use the very same key as a full scan.
    let relative = "/reports/removed.txt"
    precondition(mapped(physical + relative) == link.path + relative)
    precondition(mapped(link.path + relative) == link.path + relative)
    precondition(mapped(physical + "/Library/private.txt") == nil)
    precondition(mapped(physical + "-other" + relative) == nil)
    precondition(mapped(physical + "/reports/removed.jpg") == nil)
    settings.extraExcludedDirs = [link.path + "/reports"]
    precondition(mapped(physical + relative) == nil)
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
    for extra in ["", #",{"kind":"unknown"}"#] {
        let payload = #"{"items":[{"kind":"calculator","expression":"1+2","result":"3","score":2000}\#(extra)],"suggest_ai":false,"elapsed_ms":1}"#
        let decoded = try JSONDecoder().decode(TolerantInstantSearchResponse.self, from: Data(payload.utf8))
        precondition(decoded.response.items.count == 1)
    }
    let state = AppState()
    await state.initializeCore()
    precondition(state.core != nil)
    await state.maintainIndex(force: true)
    precondition(!state.isMaintaining && !state.isOpeningIndex && state.logs.first?.isError == false)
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

    // Warm the reader's caches before committing a document on the writer.
    guard let core = state.core else { preconditionFailure("missing test index") }
    func search(_ query: String) async throws -> InstantSearchResponseDTO {
        try await core.instantSearch(InstantSearchRequestDTO(
            query: query, apps: [], collapse_duplicates: true, limit: 12, include_folders: true
        ))
    }
    let absent = try await search("ㅈㄱㅁㅅㅅ")
    precondition(absent.items.isEmpty)
    let file = folder.appendingPathComponent("준공명세서.md")
    try "# 검수\n영구고정항목 자금 잔액".write(to: file, atomically: true, encoding: .utf8)
    let doc = try await core.indexNativeFile(filePath: file.path, homePath: root.path)
    for query in ["ㅈㄱㅁㅅㅅ", "잔액", "영구고정항목", "자금 .md"] {
        let response = try await search(query)
        guard case let .document(id, _, _, _, _, _, _, _, _) = response.items.first else {
            preconditionFailure("expected document for \(query)")
        }
        precondition(id == doc.doc_id)
    }
    let folderHit = try await search("folder")
    precondition(folderHit.items.contains { $0.id.hasPrefix("folder:") })
    for _ in 0..<20 {
        state.onQueryChanged("잔액")
        state.onQueryChanged("다른단어")
        await Task.yield()
    }
    state.onQueryChanged("영구고정항목")
    try await waitFor("latest document despite cancellations") { state.rows.first?.documentId == doc.doc_id }
    state.onLauncherClosed()
    await Task.yield()
    precondition(state.rows.isEmpty && state.query.isEmpty)
    let removed = try await core.deleteDocument(path: file.path)
    precondition(removed)
    for query in ["ㅈㄱㅁㅅㅅ", "잔액", "영구고정항목", "folder"] {
        let response = try await search(query)
        precondition(response.items.isEmpty)
    }
}
