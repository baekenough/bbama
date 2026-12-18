import AppKit
import Combine
import Foundation
import os

enum LauncherRow: Identifiable {
    case aiTrigger(query: String, providerLabel: String)
    /// Actionable row from a launcher command provider (system command, running app, Shortcut).
    case command(LauncherCommand)
    case aiDocument(RankedAIDocument)
    /// ":하트" style emoji search result.
    case emoji(EmojiMatch)
    case clipboard(ClipboardEntry)
    case snippet(SnippetMatch)
    case instant(InstantItemDTO)
    case webSearch(WebSearchMatch)
    case bookmark(BrowserBookmark)

    var id: String {
        switch self {
        case .aiTrigger: return "ai-trigger"
        case .command(let command): return "command-\(command.id)"
        case .webSearch(let match): return "web-search-\(match.keyword)"
        case .bookmark(let bookmark): return "bookmark-\(bookmark.id)"
        case .aiDocument(let doc): return doc.id
        case .instant(let item): return item.id
        case .emoji(let match): return "emoji-\(match.emoji)"
        case .clipboard(let entry): return "clipboard-\(entry.id.uuidString)"
        case .snippet(let match): return "snippet-\(match.id)"
        }
    }

    var filePath: String? {
        switch self {
        case .aiTrigger, .webSearch: return nil
        case .command: return nil
        case .aiDocument(let doc): return doc.path
        case .bookmark: return nil
        case .instant(let item):
            switch item {
            case .calculator, .tool: return nil
            case .app(_, _, let path, _, _): return path
            case .folder(let path, _, _, _, _): return path
            case .document(_, let path, _, _, _, _, _, _, _): return path
            }
        case .emoji: return nil
        case .clipboard: return nil
        case .snippet: return nil
        }
    }

    /// Lower-cased extension for document rows (nil for apps, calculator and the AI trigger).
    var documentExt: String? {
        switch self {
        case .aiDocument(let doc): return doc.ext.lowercased()
        case .instant(.document(_, _, _, _, let ext, _, _, _, _)): return ext.lowercased()
        default: return nil
        }
    }

    var documentFilename: String? {
        switch self {
        case .aiDocument(let doc): return doc.filename
        case .instant(.document(_, _, let filename, _, _, _, _, _, _)): return filename
        default: return nil
        }
    }

    var documentId: Int64? {
        switch self {
        case .aiDocument(let doc): return doc.docId
        case .instant(.document(let docId, _, _, _, _, _, _, _, _)):
            return FolderBrowseRows.isBrowseDocId(docId) ? nil : docId
        default: return nil
        }
    }
}

struct ActivityLogEntry: Identifiable {
    let id = UUID()
    let timestamp: Date
    let message: String
    let isError: Bool
}

@MainActor
final class AppState: ObservableObject {
    let settingsStore: SettingsStore
    let appScanner: AppBundleScanner
    let clipboardHistory: ClipboardMonitor
    private(set) var core: CoreBridge?
    private(set) var indexer: IndexingCoordinator?
    private(set) var cardBuilder: MemoryCardBuilder?
    private(set) var searchOrchestrator: SearchOrchestrator?

    // Launcher UI State
    @Published var query: String = "" {
        didSet {
            if query != oldValue { LauncherCommandArming.shared.reset() }
        }
    }
    @Published private(set) var isUtilityQuery = false
    private var lastInstantQuery: String?
    @Published var focusNonce: Int = 0
    @Published var rows: [LauncherRow] = [] {
        didSet {
            if let armed = LauncherCommandArming.shared.armed,
               !rows.indices.contains(selectedIndex) || rows[selectedIndex].id != "command-\(armed.id)" {
                LauncherCommandArming.shared.reset()
            }
            reconcileTextPreview()
        }
    }
    @Published var selectedIndex: Int = 0 {
        didSet {
            if selectedIndex != oldValue { LauncherCommandArming.shared.reset() }
            reconcileTextPreview()
        }
    }
    /// Date / folder filter tokens recognized in the current query (`최근7일`, `폴더:위탁`), shown as chips.
    @Published var activeSearchFilters: [SearchFilterChipDTO] = []
    @Published var isAISearching: Bool = false
    @Published var aiStatusText: String? = nil
    @Published var aiErrorText: String? = nil
    @Published var instantElapsedMs: Double = 0
    /// In-launcher text preview (HWP/HWPX, or any indexed document with ⇧⌘Y). nil = results list.
    @Published var textPreview: TextPreviewSession? = nil

    // Menu Bar & Diagnostics State
    @Published var stats: CoreStatsDTO = .empty
    @Published var indexerStatus: String = "준비 중…"
    @Published var failedDocuments: [FailedDocumentDTO] = []
    @Published var logs: [ActivityLogEntry] = []
    @Published var isBuildingCards: Bool = false
    @Published var isScanning: Bool = false
    /// Set when the launcher hotkey could not be registered (e.g. another app owns the combination).
    @Published var hotkeyRegistrationError: String? = nil

    var onRequestHideLauncher: (() -> Void)?
    var onHotkeyChanged: ((HotkeyShortcut) -> Void)?
    /// Called with `true` while the settings window records a new shortcut, so the current one can be released.
    var onHotkeyRecordingChanged: ((Bool) -> Void)?

    private static let log = Logger(subsystem: "com.sangyi.bbama", category: "indexing")

    private var periodicRescanTask: Task<Void, Never>?
    @Published private(set) var isMaintaining = false
    @Published private(set) var isOpeningIndex = true
    private var maintenanceTask: Task<Void, Never>?
    private var instantTask: Task<Void, Never>?
    private var aiSearchTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private var lastAIRankedDocs: [RankedAIDocument] = []
    private var lastAIQuery: String = ""
    private var inFlightAIQuery: String = ""
    private var lastInstantItems: [InstantItemDTO] = []

    init() {
        let store = SettingsStore()
        self.settingsStore = store
        self.appScanner = AppBundleScanner()
        self.clipboardHistory = ClipboardMonitor()

        clipboardHistory.bind(to: store)
        SnippetCenter.shared.bind(to: store)

        store.$settings
            .map(\.appSearchDirs)
            .removeDuplicates()
            .sink { [weak self] folders in
                self?.appScanner.setRegisteredFolders(folders)
            }
            .store(in: &cancellables)

        store.$settings
            .map(\.activeHotkey)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] shortcut in
                self?.onHotkeyChanged?(shortcut)
            }
            .store(in: &cancellables)
    }

    func initializeCore() async {
        guard core == nil else { return }
        let path = SettingsStore.dbPath
        indexerStatus = "검색 색인 준비 중…"
        defer { isOpeningIndex = false }
        do {
            let bridge = try await Task.detached(priority: .userInitiated) {
                try CoreBridge(dbPath: path)
            }.value
            self.core = bridge
            self.indexer = IndexingCoordinator(core: bridge)
            self.cardBuilder = MemoryCardBuilder(core: bridge)
            self.searchOrchestrator = SearchOrchestrator(core: bridge)
            self.indexerStatus = "유휴 상태"
            addLog("SQLite 코어 초기화 완료 (\(SettingsStore.dbPath))")
        } catch {
            self.core = nil
            self.indexer = nil
            self.cardBuilder = nil
            self.searchOrchestrator = nil
            self.indexerStatus = "DB 오류"
            addLog("코어 초기화 실패: \(error.localizedDescription)", isError: true)
        }
    }

    func bootstrap() {
        // Only a packaged app can be a login item. Skip command-line development runs.
        if Bundle.main.bundleURL.pathExtension == "app" {
            do {
                try settingsStore.launchAtLogin.applyDefaultIfNeeded()
            } catch {
                addLog("로그인 시 자동 실행 등록 실패: \(error.localizedDescription)", isError: true)
            }
        }

        Task { [weak self] in
            guard let self else { return }
            async let apps: Void = self.appScanner.refreshIfNeeded()
            await self.initializeCore()
            await apps
            guard self.core != nil else { return }
            await self.refreshStats()
            if !self.isUtilityQuery {
                self.instantTask?.cancel()
                self.instantTask = Task { [weak self] in
                    guard let self else { return }
                    await self.performInstantSearch(for: self.query)
                }
            }
            self.scheduleMaintenance()
            if let indexer = self.indexer {
                await indexer.setCallbacks(
                    onStatusChange: { [weak self] status in
                        Task { @MainActor in self?.indexerStatus = status }
                    },
                    onStatsChanged: { [weak self] in
                        Task { @MainActor in
                            await self?.refreshStats()
                            self?.scheduleMaintenance()
                        }
                    }
                )
                await indexer.startWatching { [weak self] in
                    await MainActor.run { self?.settingsStore.settings ?? BbamaSettings() }
                }
            }
            self.observeScanScopeChanges()
            // The periodic loop must not depend on the startup scan finishing (it can block on a privacy prompt); overlapping scans are prevented by the existing isScanning guard, and the loop logs a skip in that case.
            self.startPeriodicRescan()
            // Run an initial low-priority incremental scan on startup
            await self.triggerFullScan()
        }
    }

    /// Interval between periodic safety-net rescans. The
    /// `periodicRescanIntervalSeconds` default is a hidden testing/tuning override.
    private static func periodicRescanInterval() -> Duration {
        let value = UserDefaults.standard.double(forKey: "periodicRescanIntervalSeconds")
        if value > 0 {
            return .seconds(max(10, value))
        }
        return .seconds(3600)
    }

    /// Included folders or default exclusions changed in Settings: re-target the FSEvents
    /// stream and rescan (debounced, and after any scan already running), so the change
    /// shows up without waiting for the hourly rescan.
    private func observeScanScopeChanges() {
        settingsStore.$settings
            .map { [$0.extraIncludedDirs, $0.disabledDefaultExcludes] }
            .removeDuplicates()
            .dropFirst()
            .debounce(for: .seconds(1.5), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, let indexer = self.indexer else { return }
                    await indexer.refreshWatchedRoots()
                    while self.isScanning {
                        try? await Task.sleep(for: .seconds(2))
                    }
                    self.addLog("스캔 범위 변경: 다시 스캔합니다")
                    await self.triggerFullScan()
                }
            }
            .store(in: &cancellables)
    }

    /// Safety net for FSEvents that can be dropped (sleep, MustScanSubDirs, ...).
    /// Task.sleep(for:) uses ContinuousClock, which keeps counting during system
    /// sleep, so an overdue scan runs right after wake.
    private func startPeriodicRescan() {
        periodicRescanTask?.cancel()
        let interval = Self.periodicRescanInterval()
        periodicRescanTask = Task { [weak self] in
            let seconds = interval.components.seconds
            Self.log.notice("periodic rescan every \(seconds, privacy: .public) s")
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                if Task.isCancelled { break }
                guard let self else { break }
                if self.isScanning {
                    Self.log.notice("periodic rescan skipped: scan already running")
                } else {
                    Self.log.notice("periodic rescan: start")
                    await self.triggerFullScan()
                    Self.log.notice("periodic rescan: done")
                }
            }
        }
    }

    func addLog(_ message: String, isError: Bool = false) {
        logs.insert(ActivityLogEntry(timestamp: Date(), message: message, isError: isError), at: 0)
        if logs.count > 100 {
            logs.removeLast(logs.count - 100)
        }
    }

    func refreshStats() async {
        guard let core else { return }
        if let s = try? await core.getStats() {
            self.stats = s
        }
        if let failed = try? await core.getFailedDocuments(limit: 50) {
            self.failedDocuments = failed
        }
    }

    func onLauncherClosed() {
        instantTask?.cancel()
        cancelAISearch()
        SpellCheckService.shared.clearCache()
        LauncherCommandArming.shared.reset()
        closeTextPreview()
        query = ""
        rows = []
        selectedIndex = 0
        isUtilityQuery = false
        activeSearchFilters = []
        FolderBrowseStore.shared.reset()
    }

    func onLauncherOpened() {
        onLauncherClosed()
        Task { await appScanner.refreshIfNeeded() }
        focusNonce += 1
        aiErrorText = nil
        aiStatusText = nil
        lastAIRankedDocs = []
        lastAIQuery = ""
        inFlightAIQuery = ""
        lastInstantItems = []
        lastInstantQuery = nil
        instantTask = Task { [weak self] in
            await self?.performInstantSearch(for: "")
        }
    }

    func onQueryChanged(_ newQuery: String) {
        // The result list is about to change; a preview of the old selection would be misleading.
        if let preview = textPreview,
           preview.query.trimmingCharacters(in: .whitespacesAndNewlines)
            != newQuery.trimmingCharacters(in: .whitespacesAndNewlines) {
            closeTextPreview()
        }
        if query != newQuery {
            query = newQuery
        }
        aiErrorText = nil
        let trimmed = newQuery.trimmingCharacters(in: .whitespacesAndNewlines)

        // Do not cancel an in-flight AI search if Korean IME just committed the exact same query!
        if trimmed != lastAIQuery && trimmed != inFlightAIQuery {
            lastAIRankedDocs = []
            aiStatusText = nil
            cancelAISearch()
        }

        // An action from the previous query must never fire while the new search is pending.
        if lastInstantQuery != trimmed {
            lastInstantQuery = nil
            lastInstantItems = []
            activeSearchFilters = []
        }
        rebuildRows(for: trimmed, instantItems: lastInstantItems, suggestAI: true)

        instantTask?.cancel()
        guard !isUtilityQuery else { return }
        instantTask = Task { [weak self] in
            guard let self else { return }
            await self.performInstantSearch(for: newQuery)
        }
    }

    private func performInstantSearch(for text: String) async {
        guard let orch = searchOrchestrator else { return }
        let targetTrimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let res = try await orch.instantSearch(query: text, apps: appScanner.apps, limit: 12)
            let currentTrimmed = self.query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !Task.isCancelled, currentTrimmed == targetTrimmed else { return }
            self.instantElapsedMs = res.elapsed_ms
            self.lastInstantQuery = currentTrimmed
            self.lastInstantItems = res.items
            self.activeSearchFilters = res.filters ?? []
            rebuildRows(for: currentTrimmed, instantItems: res.items, suggestAI: res.suggest_ai)
        } catch {
            guard !Task.isCancelled else { return }
            addLog("즉시 검색 오류: \(error.localizedDescription)", isError: true)
        }
    }

    private func rebuildRows(for trimmed: String, instantItems: [InstantItemDTO], suggestAI: Bool) {
        // A dedicated query stays in its own mode, including when the result is empty or pending.
        let settings = settingsStore.settings
        let spell = settings.spellCheckEngine == .off ? nil : SpellCheckQuery.parse(trimmed)
        if spell == nil { SpellCheckService.shared.cancelPending() }
        if applyFolderBrowseRows(for: trimmed) {
            isUtilityQuery = true
            activeSearchFilters = []
            return
        }
        let utilityRows: [LauncherRow]?
        if let snippets = snippetRows(for: trimmed) {
            utilityRows = snippets
        } else if clipboardHistory.isEnabled, let term = ClipboardSearch.parse(trimmed) {
            utilityRows = clipboardHistory.search(term).map { .clipboard($0) }
        } else if let counts = charCountRows() {
            utilityRows = counts
        } else if let emoji = emojiRows(for: trimmed) {
            utilityRows = emoji
        } else if settings.browserBookmarks.enabled && BookmarkQuery.bookmarkOnlyText(trimmed) != nil {
            utilityRows = withBookmarkRows([], for: trimmed)
        } else if let spell {
            utilityRows = spellCheckRows(for: spell)
        } else {
            utilityRows = nil
        }
        if let utilityRows {
            isUtilityQuery = true
            activeSearchFilters = []
            rows = utilityRows
            if !rows.indices.contains(selectedIndex) { selectedIndex = 0 }
            return
        }
        isUtilityQuery = false
        var nextRows: [LauncherRow] = []
        if !lastAIRankedDocs.isEmpty && trimmed == lastAIQuery {
            nextRows.append(contentsOf: lastAIRankedDocs.map { .aiDocument($0) })
        }

        // "<keyword> <text>" (e.g. "n 견적서") offers a web search as the first row;
        // after an explicit AI search it goes below the AI results so Enter still opens the top AI match.
        if let webMatch = WebSearchMatcher.match(query: trimmed, keywords: settingsStore.settings.webSearchKeywords) {
            nextRows.append(.webSearch(webMatch))
        }

        let aiDocIds = Set(lastAIRankedDocs.map(\.docId))
        let instantRows: [LauncherRow] = instantItems.compactMap { item in
            if case .document(let docId, _, _, _, _, _, _, _, _) = item, aiDocIds.contains(docId) {
                return nil
            }
            return .instant(item)
        }

        let resolved = lastInstantQuery == trimmed || searchOrchestrator == nil
        if resolved && !trimmed.isEmpty && lastAIRankedDocs.isEmpty {
            let trigger = LauncherRow.aiTrigger(
                query: trimmed,
                providerLabel: settingsStore.settings.provider.shortName
            )
            if instantRows.isEmpty && trimmed.count >= 2 {
                nextRows.append(trigger)
            } else {
                nextRows.append(contentsOf: instantRows)
                if suggestAI || trimmed.count >= 3 {
                    nextRows.append(trigger)
                }
            }
        } else {
            nextRows.append(contentsOf: instantRows)
        }
        // Avoid making a partial command match the default action before local hits arrive.
        if resolved && activeSearchFilters.isEmpty && !WebSearchFallback.hasExtensionFilter(trimmed) {
            nextRows = withCommandRows(nextRows, for: trimmed)
            nextRows = withCurrencyRows(nextRows, for: trimmed)
            nextRows = withParcelRows(nextRows, for: trimmed)
            nextRows = withBookmarkRows(nextRows, for: trimmed)
            nextRows = withWebFallbackRows(nextRows, for: trimmed)
        }
        // Entering a web keyword selects the browser action. Subsequent local
        // results must not undo an explicit selection within that search.
        var nextIndex = nextRows.indices.contains(selectedIndex) ? selectedIndex : 0
        if case .webSearch? = nextRows.first {
            if rows.first?.id != nextRows.first?.id {
                nextIndex = 0
            } else if rows.indices.contains(selectedIndex) {
                let selectedID = rows[selectedIndex].id
                nextIndex = nextRows.firstIndex { $0.id == selectedID } ?? 0
            }
        }
        self.rows = nextRows
        selectedIndex = nextIndex
    }

    func triggerAISearch(bypassCache: Bool = false) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isUtilityQuery, !trimmed.isEmpty, let orch = searchOrchestrator else { return }

        cancelAISearch()
        inFlightAIQuery = trimmed
        isAISearching = true
        aiErrorText = nil
        aiStatusText = bypassCache
            ? "\(settingsStore.settings.provider.shortName) 강제 재검색 중…"
            : "\(settingsStore.settings.provider.shortName)로 내 문서 찾는 중…"
        let settings = settingsStore.settings

        aiSearchTask = Task { [weak self] in
            guard let self else { return }
            do {
                let outcome = try await orch.naturalSearch(
                    query: trimmed,
                    settings: settings,
                    currentSettings: { [settingsStore] in settingsStore.settings },
                    bypassCache: bypassCache
                )
                guard !Task.isCancelled else { return }

                self.isAISearching = false
                self.inFlightAIQuery = ""
                self.lastAIQuery = trimmed
                self.lastAIRankedDocs = outcome.documents

                let secStr = outcome.fromCache
                    ? String(format: "캐시 히트 %.1fms", outcome.elapsedMs)
                    : String(format: "%@ %.1f초 (%@건 검토)", settings.provider.shortName, outcome.elapsedMs / 1000.0, outcome.candidateCount.groupedString)
                self.aiStatusText = outcome.documents.isEmpty
                    ? "일치하는 문서를 찾지 못했습니다 (\(secStr))"
                    : secStr

                self.addLog("AI 검색 '\(trimmed)' → \(outcome.documents.count.groupedString)건 (\(secStr))")

                // Immediately place AI results at the very top of rows without waiting on another instant search!
                self.rebuildRows(for: trimmed, instantItems: self.lastInstantItems, suggestAI: false)
                self.selectedIndex = 0
                await self.refreshStats()
            } catch is CancellationError {
                self.isAISearching = false
                self.inFlightAIQuery = ""
            } catch AIProviderError.cancelled {
                self.isAISearching = false
                self.inFlightAIQuery = ""
            } catch {
                self.isAISearching = false
                self.inFlightAIQuery = ""
                self.aiStatusText = nil
                self.aiErrorText = error.localizedDescription
                self.addLog("AI 검색 실패: \(error.localizedDescription)", isError: true)
            }
        }
    }

    func cancelAISearch() {
        aiSearchTask?.cancel()
        aiSearchTask = nil
        isAISearching = false
        inFlightAIQuery = ""
    }

    // MARK: - Keyboard Navigation & Actions

    func moveSelection(_ delta: Int) {
        guard !rows.isEmpty else { return }
        selectedIndex = (selectedIndex + delta + rows.count) % rows.count
    }

    func activateSelected(revealInFinder: Bool = false) {
        // Empty or pending results have no default action. Tab still requests AI explicitly.
        guard rows.indices.contains(selectedIndex) else { return }
        let row = rows[selectedIndex]
        switch row {
        case .aiTrigger:
            triggerAISearch(bypassCache: false)

        case .command(let command):
            let option = NSEvent.modifierFlags.contains(.option)
            runLauncherCommand(command, alternate: command.alternate != nil && option, event: NSApp?.currentEvent)

        case .clipboard(let entry):
            // ↩ pastes into the previous app; ⌘↩ only copies.
            let outcome = clipboardHistory.restore(entry, paste: !revealInFinder) { onRequestHideLauncher?() }
            switch outcome {
            case .pasteRequested: addLog("클립보드 기록 붙여넣기 요청")
            case .unavailable: addLog("기록이 만료되었거나 복사할 수 없습니다")
            case .copied: addLog("클립보드 기록 복사됨")
            case .copiedNeedsAccessibility:
                addLog("클립보드 기록을 복사했습니다. 자동 붙여넣기는 손쉬운 사용 권한이 필요합니다 (⌘V로 붙여넣기).")
            }

        case .snippet(let match):
            activateSnippet(match, copyOnly: revealInFinder)

        case .aiDocument(let doc):
            openFile(path: doc.path, docId: doc.docId, revealInFinder: revealInFinder)

        case .bookmark(let bookmark):
            openBookmark(bookmark, inDefaultBrowser: revealInFinder)

        case .webSearch(let match):
            if WebPageOpener.open(match.url) {
                addLog("웹 검색: \(match.name)")
                onRequestHideLauncher?()
            } else {
                aiErrorText = "\(match.name) 검색 주소를 열지 못했습니다"
            }

        case .emoji(let match):
            activateEmoji(match, paste: !revealInFinder)

        case .instant(let item):
            switch item {
            case .calculator(_, let result, _):
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(result, forType: .string)
                aiStatusText = "계산 결과 '\(result)' 복사됨"
                onRequestHideLauncher?()

            case .tool(let kind, _, let result, _):
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(result, forType: .string)
                aiStatusText = kind.copiedStatus(result)
                onRequestHideLauncher?()

            case .app(_, _, let path, _, _):
                appScanner.recordLaunch(path: path)
                let url = URL(fileURLWithPath: path)
                if revealInFinder {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } else {
                    NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
                }
                onRequestHideLauncher?()

            case .folder(let path, _, _, _, _):
                // ↩ opens the folder in Finder, ⌘↩ shows it selected in its parent folder.
                let url = URL(fileURLWithPath: path, isDirectory: true)
                if revealInFinder {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } else if !NSWorkspace.shared.open(url) {
                    aiStatusText = "폴더를 열 수 없습니다 (옮겨졌거나 지워졌을 수 있음)"
                    return
                }
                onRequestHideLauncher?()

            case .document(let docId, let path, _, _, _, _, _, _, _):
                openFile(path: path, docId: FolderBrowseRows.isBrowseDocId(docId) ? nil : docId, revealInFinder: revealInFinder)
            }
        }
    }

    /// ⌘Y: Quick Look for formats macOS can render, bbama's stored-text preview for HWP/HWPX
    /// (and for indexed files that no longer exist on disk). ⇧⌘Y (`forceText`) uses the text
    /// preview for any indexed document. Pressing it again closes the preview.
    func quickLookSelected(forceText: Bool = false) {
        guard rows.indices.contains(selectedIndex) else { return }
        let row = rows[selectedIndex]
        let route = previewRoute(for: row, forceText: forceText)

        if let current = textPreview {
            closeTextPreview()
            if case .text(let docId) = route, docId == current.docId { return } // toggle off
        }

        switch route {
        case .text:
            QuickLookController.shared.closeIfVisible()
            openTextPreview(for: row, forced: forceText)
        case .quickLook(let path):
            QuickLookController.shared.togglePreview(for: path)
        case .none:
            break
        }
    }

    func closeTextPreview() {
        textPreviewLoad?.cancel()
        textPreviewLoad = nil
        textPreview = nil
    }

    private var textPreviewLoad: Task<Void, Never>?

    private func previewRoute(for row: LauncherRow, forceText: Bool) -> PreviewRoute {
        let path = row.filePath
        return TextPreviewPolicy.route(
            path: path,
            ext: row.documentExt,
            docId: row.documentId,
            fileExists: path.map { FileManager.default.fileExists(atPath: $0) } ?? false,
            forceText: forceText
        )
    }

    /// Arrow keys while the preview is open: show the newly selected document, or go back to the list.
    private func reconcileTextPreview() {
        guard let preview = textPreview else { return }
        guard rows.indices.contains(selectedIndex) else {
            closeTextPreview()
            return
        }
        let row = rows[selectedIndex]
        guard row.documentId != preview.docId || row.filePath != preview.path else { return }
        if case .text = previewRoute(for: row, forceText: preview.forced) {
            openTextPreview(for: row, forced: preview.forced)
        } else {
            closeTextPreview()
        }
    }

    private func openTextPreview(for row: LauncherRow, forced: Bool) {
        guard let docId = row.documentId, let path = row.filePath else { return }
        textPreviewLoad?.cancel()
        let session = TextPreviewSession(
            docId: docId,
            path: path,
            filenameHint: row.documentFilename ?? (path as NSString).lastPathComponent,
            query: query.trimmingCharacters(in: .whitespacesAndNewlines),
            forced: forced
        )
        textPreview = session
        guard let core else {
            textPreview?.phase = .failed("인덱스 DB를 열지 못해 미리보기를 표시할 수 없습니다.")
            return
        }
        let sessionId = session.id
        textPreviewLoad = Task { [weak self] in
            let phase: TextPreviewSession.Phase
            do {
                let doc = try await core.getDocumentText(docId: docId)
                // Table cleanup and composition can take a few ms on long documents: keep it off the main actor.
                phase = .loaded(await Task.detached(priority: .userInitiated) { LoadedTextPreview(doc: doc) }.value)
            } catch {
                phase = .failed("본문을 불러오지 못했습니다: \(error.localizedDescription)")
            }
            guard !Task.isCancelled, let self, self.textPreview?.id == sessionId else { return }
            self.textPreview?.phase = phase
        }
    }

    func copySelectedPath() {
        guard rows.indices.contains(selectedIndex), let path = rows[selectedIndex].filePath else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
        aiStatusText = "경로 복사됨"
    }

    private func openFile(path: String, docId: Int64?, revealInFinder: Bool) {
        let url = URL(fileURLWithPath: path)
        if revealInFinder {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url)
        }
        if let docId, let core {
            Task { try? await core.recordOpen(docId: docId) }
        }
        onRequestHideLauncher?()
    }

    // MARK: - Indexing & Maintenance

    private func scheduleMaintenance() {
        maintenanceTask?.cancel()
        maintenanceTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled, let self else { return }
            if self.isScanning || self.isBuildingCards || self.isMaintaining {
                self.scheduleMaintenance()
                return
            }
            await self.maintainIndex(force: false)
        }
    }

    func maintainIndex(force: Bool) async {
        guard let core, !isMaintaining, !isScanning, !isBuildingCards else { return }
        isMaintaining = true
        defer { isMaintaining = false }
        do {
            if try await core.maintainIndex(force: force) {
                await refreshStats()
                addLog("검색 인덱스 및 DB 공간 정리 완료")
            }
        } catch {
            addLog("DB 최적화 실패: \(error.localizedDescription)", isError: true)
        }
    }

    func triggerFullScan() async {
        guard let indexer, !isScanning else { return }
        isScanning = true
        defer {
            isScanning = false
            scheduleMaintenance()
        }
        let msg = await indexer.runFullScan(settings: settingsStore.settings)
        addLog(msg)
        await refreshStats()
        if settingsStore.settings.autoBuildCards && stats.pending_card_count > 0 {
            await triggerBuildMemoryCards()
        }
    }

    func triggerBuildMemoryCards() async {
        guard let cardBuilder, !isBuildingCards else { return }
        isBuildingCards = true
        defer {
            isBuildingCards = false
            scheduleMaintenance()
        }
        let msg = await cardBuilder.buildAllPending(
            settings: settingsStore.settings,
            currentSettings: { [settingsStore] in settingsStore.settings },
            onProgress: { [weak self] status in
                Task { @MainActor in self?.indexerStatus = status }
            },
            onBatchSaved: { [weak self] in
                Task { @MainActor in await self?.refreshStats() }
            }
        )
        addLog(msg)
        await refreshStats()
    }

    func cancelBuildMemoryCards() {
        Task { await cardBuilder?.requestCancel() }
    }

    func clearAICache() async {
        guard let core else { return }
        try? await core.clearAICache()
        addLog("로컬 AI 검색 캐시를 비웠습니다.")
        await refreshStats()
    }

    func resetIndex() async {
        guard let core else { return }
        do {
            try await core.resetIndex()
        } catch {
            addLog("인덱스 초기화 실패: \(error.localizedDescription)", isError: true)
            return
        }
        scheduleMaintenance()
        addLog("인덱스를 초기화했습니다.")
        await refreshStats()
    }

    func testAIConnection() async -> Result<String, Error> {
        let settings = settingsStore.settings
        let provider = AIProviderFactory.make(from: settings)
        let model = settings.activeSearchModel.isEmpty ? nil : settings.activeSearchModel
        let started = ContinuousClock.now
        do {
            let res: AIPingResponse = try await provider.completeJSON(
                systemPrompt: "Respond strictly with JSON matching the schema.",
                userPrompt: "Return ok=true and message='connected'.",
                jsonSchema: AIPromptLibrary.pingSchema,
                model: model,
                timeout: 25
            )
            let dur = started.duration(to: .now)
            let sec = Double(dur.components.seconds) + Double(dur.components.attoseconds) / 1e18
            let msg = "\(settings.provider.displayName) 연결 성공 (\(String(format: "%.1f", sec))초 · \(res.message))"
            addLog(msg)
            return .success(msg)
        } catch {
            addLog("AI 연결 테스트 실패: \(error.localizedDescription)", isError: true)
            return .failure(error)
        }
    }
}
