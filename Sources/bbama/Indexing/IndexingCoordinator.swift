import Foundation

actor IndexingCoordinator {
    private let core: CoreBridge
    private let homePath: String
    private let resolvedHome: String
    private var watcher: FSEventsWatcher?
    private var watchedRoots: [String] = []
    private var watchGetSettings: (@Sendable () async -> BbamaSettings)?
    private var isScanning = false
    private var pendingChangedPaths = Set<String>()
    private var debounceTask: Task<Void, Never>?
    private var firstPendingAt: ContinuousClock.Instant?

    private static let debounceInterval: Duration = .seconds(3)
    private static let maxPendingWait: Duration = .seconds(15)

    private var onStatusChange: (@Sendable (String) -> Void)?
    private var onStatsChanged: (@Sendable () -> Void)?

    /// Folder names skipped at any depth unless the user turns them off
    /// (mirrors DEFAULT_EXCLUDED_DIR_NAMES in core/src/scanner/filter.rs).
    static let defaultExcludedDirNames: [String] = [
        "Library", "Google Drive", "Dropbox", "OneDrive", "Applications",
        "Movies", "Music", "Pictures", "Public", "node_modules", "build",
        "dist", "target", "DerivedData", "Pods", "venv", "site-packages",
        "__pycache__", "vendor", "Trash", "Caches", "cache", "temp", "tmp",
        "sessions", "testdata", "fixtures", "coverage", "htmlcov", "logs",
        "bower_components"
    ]

    /// A user-added scan root: `path` as entered (used for document paths, e.g. ~/OneDrive/...)
    /// and `resolved` with symlinks resolved, which is what FSEvents reports.
    struct ScanRoot: Sendable, Equatable {
        let path: String
        let resolved: String
    }

    // FSEvents uses the physical path. Foundation can turn /private/tmp back
    // into /tmp, even when resolving symlinks. Resolve the root, not each file:
    // a removed file no longer has a realpath.
    static func physicalRoot(_ path: String) -> String {
        guard let ptr = realpath(path, nil) else { return (path as NSString).resolvingSymlinksInPath }
        defer { free(ptr) }
        return String(cString: ptr)
    }

    static func includedRoots(_ settings: BbamaSettings) -> [ScanRoot] {
        var seen = Set<String>()
        return settings.extraIncludedDirs.compactMap { raw in
            let expanded = (raw.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
            guard !expanded.isEmpty else { return nil }
            let path = expanded.count > 1 && expanded.hasSuffix("/") ? String(expanded.dropLast()) : expanded
            let resolved = physicalRoot(path)
            guard seen.insert(resolved).inserted else { return nil }
            return ScanRoot(path: path, resolved: resolved)
        }
    }

    static func ignoredSegments(_ settings: BbamaSettings) -> Set<String> {
        Set(defaultExcludedDirNames).subtracting(settings.disabledDefaultExcludes)
    }

    /// True for cloud "online-only" placeholders (SF_DATALESS). Uses lstat only, which never
    /// triggers a download; reading such a file would.
    nonisolated static func isDataless(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return st.st_flags & 0x4000_0000 != 0 // SF_DATALESS
    }

    init(core: CoreBridge, homePath: String = NSHomeDirectory()) {
        self.core = core
        self.homePath = homePath
        self.resolvedHome = Self.physicalRoot(homePath)
    }

    func setCallbacks(
        onStatusChange: @escaping @Sendable (String) -> Void,
        onStatsChanged: @escaping @Sendable () -> Void
    ) {
        self.onStatusChange = onStatusChange
        self.onStatsChanged = onStatsChanged
    }

    func startWatching(getSettings: @escaping @Sendable () async -> BbamaSettings) async {
        watchGetSettings = getSettings
        let settings = await getSettings()
        let roots = watchRoots(for: settings)
        let watcher = FSEventsWatcher { [weak self] paths in
            guard let self else { return }
            Task {
                await self.handleFSEvents(paths: paths, getSettings: getSettings)
            }
        }
        watcher.start(rootPaths: roots)
        self.watcher = watcher
        self.watchedRoots = roots
    }

    /// Re-targets the FSEvents stream after the user changes the included folders.
    func refreshWatchedRoots() async {
        guard let getSettings = watchGetSettings, let watcher else { return }
        let roots = watchRoots(for: await getSettings())
        guard roots != watchedRoots else { return }
        watcher.start(rootPaths: roots)
        watchedRoots = roots
    }

    private func watchRoots(for settings: BbamaSettings) -> [String] {
        // FSEvents reports resolved paths, so watch the resolved roots.
        var roots = [resolvedHome]
        for root in Self.includedRoots(settings) where !roots.contains(root.resolved) {
            roots.append(root.resolved)
        }
        return roots
    }

    /// Maps an FSEvents path to the path the scanner uses for the same file and checks it
    /// against the exclusion rules. Returns nil when the file should be ignored.
    static func indexPath(
        forEvent path: String,
        homePath: String,
        resolvedHome: String? = nil,
        settings: BbamaSettings,
        allowedExts: Set<String>
    ) -> String? {
        let ignored = ignoredSegments(settings)
        let home = homePath.hasSuffix("/") ? String(homePath.dropLast()) : homePath

        func eligible(relative: String) -> Bool {
            for comp in relative.split(separator: "/") {
                if comp.hasPrefix(".") { return false }
                if ignored.contains(String(comp)) { return false }
            }
            return true
        }

        var candidate: String?
        // 1. Under the home walk (same rule the scanner applies to the home root).
        let base = path.hasPrefix(home + "/") ? home : (resolvedHome ?? physicalRoot(home))
        if path.hasPrefix(base + "/") {
            let relative = String(path.dropFirst(base.count + 1))
            if eligible(relative: relative) { candidate = home + "/" + relative }
        }
        if candidate == nil {
            // 2. Under a user-added root: only the part below the root is checked, so
            //    ~/Library/CloudStorage/... is accepted for an included ~/OneDrive.
            let roots = includedRoots(settings).sorted { $0.resolved.count > $1.resolved.count }
            for root in roots {
                for base in [root.resolved, root.path] where path.hasPrefix(base + "/") {
                    let rest = String(path.dropFirst(base.count + 1))
                    if eligible(relative: rest) {
                        candidate = root.path + "/" + rest
                    }
                    break
                }
                if candidate != nil { break }
            }
        }
        guard let mapped = candidate else { return nil }

        if !settings.extraExcludedDirs.isEmpty {
            let names = [mapped, path, (mapped as NSString).resolvingSymlinksInPath]
            for ex in settings.extraExcludedDirs where !ex.isEmpty {
                let expanded = (ex as NSString).expandingTildeInPath
                for prefix in [expanded, physicalRoot(expanded)] {
                    let dir = prefix.hasSuffix("/") ? prefix : prefix + "/"
                    if names.contains(where: { $0.hasPrefix(dir) }) { return nil }
                }
            }
        }
        let ext = URL(fileURLWithPath: mapped).pathExtension.lowercased()
        return allowedExts.contains(ext) ? mapped : nil
    }

    func stopWatching() {
        watcher?.stop()
        watcher = nil
        debounceTask?.cancel()
    }

    private func handleFSEvents(paths: [String], getSettings: @escaping @Sendable () async -> BbamaSettings) async {
        let settings = await getSettings()
        let allowedExts = Set(settings.allowedExtensions.map { $0.lowercased() })

        var addedEligible = false
        for p in paths {
            guard let mapped = Self.indexPath(forEvent: p, homePath: homePath, resolvedHome: resolvedHome, settings: settings, allowedExts: allowedExts) else {
                continue
            }
            pendingChangedPaths.insert(mapped)
            addedEligible = true
        }

        // Look at this callback, not the cumulative set: unrelated callbacks (e.g. ~/Library
        // churn) would otherwise keep restarting the debounce and postpone the flush forever.
        guard addedEligible else { return }

        // Cap the total wait: under continuous churn of eligible files the debounce would
        // otherwise restart forever, so flush at most maxPendingWait after the first pending path.
        let now = ContinuousClock.now
        if firstPendingAt == nil { firstPendingAt = now }
        let deadline = firstPendingAt! + Self.maxPendingWait
        let delay = min(Self.debounceInterval, max(.zero, deadline - now))

        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            let latestSettings = await getSettings()
            await self.flushPendingChanges(settings: latestSettings)
        }
    }

    private func flushPendingChanges(settings: BbamaSettings) async {
        let batch = Array(pendingChangedPaths)
        pendingChangedPaths.removeAll()
        firstPendingAt = nil
        guard !batch.isEmpty else { return }

        let fm = FileManager.default
        var deleted = false
        var nativeQueue: [String] = []
        var kordocQueue: [String] = []
        var placeholderQueue: [String] = []
        let nativeExts: Set<String> = ["md", "txt", "csv", "html", "htm"]

        let roots = Self.includedRoots(settings)
        let allowed = Set(settings.allowedExtensions.map { $0.lowercased() })
        for path in batch {
            // Scope or mount status may change during the debounce interval.
            guard Self.indexPath(forEvent: path, homePath: homePath, resolvedHome: resolvedHome, settings: settings, allowedExts: allowed) == path else { continue }
            if !fm.fileExists(atPath: path) {
                if roots.contains(where: { path.hasPrefix($0.path + "/") && !fm.isReadableFile(atPath: $0.path) }) {
                    continue
                }
                if (try? await core.deleteDocument(path: path)) == true { deleted = true }
                continue
            }
            if Self.isDataless(path) {
                placeholderQueue.append(path)
                continue
            }
            let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
            if nativeExts.contains(ext) {
                nativeQueue.append(path)
            } else {
                kordocQueue.append(path)
            }
        }

        if !nativeQueue.isEmpty || !kordocQueue.isEmpty || !placeholderQueue.isEmpty {
            onStatusChange?("변경된 문서 \((nativeQueue.count + kordocQueue.count + placeholderQueue.count).groupedString)개 인덱싱 중…")
            await processQueues(nativeFiles: nativeQueue, kordocFiles: kordocQueue, placeholderFiles: placeholderQueue, settings: settings)
            onStatusChange?("유휴 상태")
            onStatsChanged?()
        } else if deleted {
            onStatsChanged?()
        }
    }

    func runFullScan(settings: BbamaSettings) async -> String {
        guard !isScanning else { return "이미 스캔 중입니다." }
        isScanning = true
        defer { isScanning = false }

        onStatusChange?("홈 폴더 스캔 중…")
        do {
            let diff = try await core.scanDiff(rootPath: homePath, config: settings.toScanConfig())

            for deleted in diff.deleted_paths {
                _ = try? await core.deleteDocument(path: deleted)
            }

            let placeholders = diff.placeholder_files ?? []
            let totalToParse = diff.native_files.count + diff.kordoc_files.count + placeholders.count
            if totalToParse == 0 {
                onStatusChange?("유휴 상태")
                onStatsChanged?()
                return "변경 없음 (총 \(diff.scanned_total.groupedString)개 문서 최신)"
            }

            onStatusChange?("문서 \(totalToParse.groupedString)개 파싱 중…")
            await processQueues(nativeFiles: diff.native_files, kordocFiles: diff.kordoc_files, placeholderFiles: placeholders, settings: settings)
            onStatusChange?("유휴 상태")
            onStatsChanged?()
            let cloudNote = placeholders.isEmpty ? "" : " (온라인 전용 \(placeholders.count.groupedString)개는 파일명만)"
            return "스캔 완료: 신규/변경 \(totalToParse.groupedString)개\(cloudNote), 삭제 \(diff.deleted_paths.count.groupedString)개"
        } catch {
            onStatusChange?("스캔 오류")
            return "스캔 실패: \(error.localizedDescription)"
        }
    }

    /// Indexes an online-only file by name/path only: no content is read, so nothing is downloaded.
    private func indexPlaceholder(_ path: String) async {
        let parsed = ParsedDocInputDTO(
            path: path,
            home_path: homePath,
            title: nil,
            toc: [],
            has_tables: false,
            preview: "",
            sections: []
        )
        _ = try? await core.upsertParsedDocument(parsed)
    }

    private func processQueues(nativeFiles: [String], kordocFiles: [String], placeholderFiles: [String] = [], settings: BbamaSettings) async {
        // 0. Cloud online-only files: name/path only (cheap, never downloads).
        for path in placeholderFiles {
            await indexPlaceholder(path)
        }

        // 1. Prioritize kordoc office documents (hwp/hwpx/pdf/docx/xlsx/pptx) FIRST in mtime-descending order!
        if !kordocFiles.isEmpty {
            let runner = KordocRunner(
                bunPath: SettingsStore.resolveBunPath(settings.bunPath) ?? "",
                workerScriptPath: settings.kordocWorkerPath,
                ocrEnabled: ImageOCR.isEnabled(allowedExtensions: settings.allowedExtensions)
            )

            let chunkSize = 15
            var idx = 0
            while idx < kordocFiles.count {
                let end = min(idx + chunkSize, kordocFiles.count)
                // A file can be evicted to online-only between the scan and now: never hand it to kordoc.
                var chunk: [String] = []
                for path in kordocFiles[idx..<end] {
                    if Self.isDataless(path) {
                        await indexPlaceholder(path)
                    } else {
                        chunk.append(path)
                    }
                }
                if chunk.isEmpty {
                    idx = end
                    continue
                }
                onStatusChange?("문서 파싱 중 (\((idx + 1).groupedString)~\(end.groupedString)/\(kordocFiles.count.groupedString))…")

                do {
                    let results = try await runner.parseBatch(files: chunk)
                    let byPath = Dictionary(uniqueKeysWithValues: results.map { ($0.path, $0) })

                    for filePath in chunk {
                        if let res = byPath[filePath], res.success {
                            let parsed = ParsedDocInputDTO(
                                path: res.path,
                                home_path: homePath,
                                title: res.title,
                                toc: res.toc ?? [],
                                has_tables: res.has_tables ?? false,
                                preview: res.preview ?? "",
                                sections: res.sections ?? []
                            )
                            _ = try? await core.upsertParsedDocument(parsed)
                        } else {
                            let errMsg = byPath[filePath]?.error ?? "kordoc 결과를 반환하지 않았습니다."
                            try? await core.markParseFailed(ParseFailureInputDTO(
                                path: filePath,
                                home_path: homePath,
                                error: errMsg
                            ))
                        }
                    }
                } catch {
                    for filePath in chunk {
                        try? await core.markParseFailed(ParseFailureInputDTO(
                            path: filePath,
                            home_path: homePath,
                            error: error.localizedDescription
                        ))
                    }
                }
                onStatsChanged?()
                idx = end
            }
        }

        // 2. Native text files (.md/.txt/.csv/.html/.htm) in Rust (~1ms each)
        for (i, path) in nativeFiles.enumerated() {
            do {
                _ = try await core.indexNativeFile(filePath: path, homePath: homePath)
            } catch {
                try? await core.markParseFailed(ParseFailureInputDTO(
                    path: path,
                    home_path: homePath,
                    error: error.localizedDescription
                ))
            }
            if i % 100 == 99 {
                onStatusChange?("텍스트 색인 중 (\((i + 1).groupedString)/\(nativeFiles.count.groupedString))…")
                onStatsChanged?()
            }
        }
    }
}
