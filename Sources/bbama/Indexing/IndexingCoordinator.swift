import Foundation

actor IndexingCoordinator {
    private let core: CoreBridge
    private let homePath: String
    private var watcher: FSEventsWatcher?
    private var isScanning = false
    private var pendingChangedPaths = Set<String>()
    private var debounceTask: Task<Void, Never>?
    private var firstPendingAt: ContinuousClock.Instant?

    private static let debounceInterval: Duration = .seconds(3)
    private static let maxPendingWait: Duration = .seconds(15)

    private var onStatusChange: (@Sendable (String) -> Void)?
    private var onStatsChanged: (@Sendable () -> Void)?

    private static let ignoredSegments: Set<String> = [
        "Library", "Google Drive", "Dropbox", "OneDrive", "Applications",
        "Movies", "Music", "Pictures", "Public", "node_modules", "build",
        "dist", "target", "DerivedData", "Pods", "venv", "site-packages",
        "__pycache__", "vendor", "Trash", "Caches", "cache", "temp", "tmp",
        "sessions", "testdata", "fixtures", "coverage", "htmlcov", "logs",
        "bower_components"
    ]

    init(core: CoreBridge, homePath: String = NSHomeDirectory()) {
        self.core = core
        self.homePath = homePath
    }

    func setCallbacks(
        onStatusChange: @escaping @Sendable (String) -> Void,
        onStatsChanged: @escaping @Sendable () -> Void
    ) {
        self.onStatusChange = onStatusChange
        self.onStatsChanged = onStatsChanged
    }

    func startWatching(getSettings: @escaping @Sendable () async -> BbamaSettings) {
        let watcher = FSEventsWatcher { [weak self] paths in
            guard let self else { return }
            Task {
                await self.handleFSEvents(paths: paths, getSettings: getSettings)
            }
        }
        watcher.start(rootPath: homePath)
        self.watcher = watcher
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
            guard quickPathEligible(path: p, allowedExts: allowedExts, extraExcluded: settings.extraExcludedDirs) else {
                continue
            }
            pendingChangedPaths.insert(p)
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

    private func quickPathEligible(path: String, allowedExts: Set<String>, extraExcluded: [String]) -> Bool {
        let components = path.split(separator: "/")
        for comp in components {
            if comp.hasPrefix(".") { return false }
            if Self.ignoredSegments.contains(String(comp)) { return false }
        }
        for ex in extraExcluded where !ex.isEmpty {
            let trimmed = ex.hasSuffix("/") ? String(ex.dropLast()) : ex
            if path == trimmed || path.hasPrefix(trimmed + "/") { return false }
        }
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        return allowedExts.contains(ext)
    }

    private func flushPendingChanges(settings: BbamaSettings) async {
        let batch = Array(pendingChangedPaths)
        pendingChangedPaths.removeAll()
        firstPendingAt = nil
        guard !batch.isEmpty else { return }

        let fm = FileManager.default
        var nativeQueue: [String] = []
        var kordocQueue: [String] = []
        let nativeExts: Set<String> = ["md", "txt", "csv"]

        for path in batch {
            if !fm.fileExists(atPath: path) {
                _ = try? await core.deleteDocument(path: path)
                continue
            }
            let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
            if nativeExts.contains(ext) {
                nativeQueue.append(path)
            } else {
                kordocQueue.append(path)
            }
        }

        if !nativeQueue.isEmpty || !kordocQueue.isEmpty {
            onStatusChange?("변경된 문서 \(nativeQueue.count + kordocQueue.count)개 인덱싱 중…")
            await processQueues(nativeFiles: nativeQueue, kordocFiles: kordocQueue, settings: settings)
            onStatusChange?("유휴 상태")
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

            let totalToParse = diff.native_files.count + diff.kordoc_files.count
            if totalToParse == 0 {
                onStatusChange?("유휴 상태")
                onStatsChanged?()
                return "변경 없음 (총 \(diff.scanned_total)개 문서 최신)"
            }

            onStatusChange?("문서 \(totalToParse)개 파싱 중…")
            await processQueues(nativeFiles: diff.native_files, kordocFiles: diff.kordoc_files, settings: settings)
            onStatusChange?("유휴 상태")
            onStatsChanged?()
            return "스캔 완료: 신규/변경 \(totalToParse)개, 삭제 \(diff.deleted_paths.count)개"
        } catch {
            onStatusChange?("스캔 오류")
            return "스캔 실패: \(error.localizedDescription)"
        }
    }

    private func processQueues(nativeFiles: [String], kordocFiles: [String], settings: BbamaSettings) async {
        // 1. Prioritize kordoc office documents (hwp/hwpx/pdf/docx/xlsx/pptx) FIRST in mtime-descending order!
        if !kordocFiles.isEmpty {
            let runner = KordocRunner(
                bunPath: SettingsStore.resolveBunPath(settings.bunPath) ?? "",
                workerScriptPath: settings.kordocWorkerPath
            )

            let chunkSize = 15
            var idx = 0
            while idx < kordocFiles.count {
                let end = min(idx + chunkSize, kordocFiles.count)
                let chunk = Array(kordocFiles[idx..<end])
                onStatusChange?("문서 파싱 중 (\(idx + 1)~\(end)/\(kordocFiles.count))…")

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

        // 2. Native text files (.md/.txt/.csv) in Rust (~1ms each)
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
                onStatusChange?("텍스트 색인 중 (\(i + 1)/\(nativeFiles.count))…")
                onStatsChanged?()
            }
        }
    }
}
