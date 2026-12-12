import Foundation

struct KordocWorkerResult: Decodable, Sendable {
    let path: String
    let success: Bool
    let title: String?
    let toc: [String]?
    let has_tables: Bool?
    let preview: String?
    let sections: [SectionInputDTO]?
    let error: String?
}

enum KordocRunnerError: LocalizedError {
    case binaryNotFound(String)
    case workerScriptNotFound(String)
    case executionFailed(Int32, String)

    var errorDescription: String? {
        switch self {
        case .binaryNotFound(let p):
            return p.isEmpty
                ? "bun 실행 파일을 찾을 수 없습니다 (앱에 포함된 Bun과 시스템 Bun 모두 없음)"
                : "bun 실행 파일을 찾을 수 없습니다: \(p)"
        case .workerScriptNotFound(let p): return "kordoc-worker.mjs를 찾을 수 없습니다: \(p)"
        case .executionFailed(let code, let err): return "kordoc 워커 오류(exit \(code)): \(err)"
        }
    }
}

/// Tracks live worker processes so they can be terminated when the app quits.
final class KordocProcessRegistry: @unchecked Sendable {
    static let shared = KordocProcessRegistry()
    private let lock = NSLock()
    private var processes: [ObjectIdentifier: Process] = [:]

    func add(_ p: Process) {
        lock.lock(); processes[ObjectIdentifier(p)] = p; lock.unlock()
    }

    func remove(_ p: Process) {
        lock.lock(); processes[ObjectIdentifier(p)] = nil; lock.unlock()
    }

    func terminateAll() {
        lock.lock()
        let all = Array(processes.values)
        processes.removeAll()
        lock.unlock()
        for p in all where p.isRunning { p.terminate() }
    }
}

struct KordocRunner: Sendable {
    let bunPath: String
    let workerScriptPath: String
    var ocrEnabled = false

    func parseBatch(files: [String], maxChars: Int = 40_000) async throws -> [KordocWorkerResult] {
        // Images (and scanned PDFs) are recognized on-device with Vision when 이미지 글자 검색 is on.
        if let routed = try await ImageOCRRouter.route(files: files, maxChars: maxChars, runner: self) { return routed }
        guard !files.isEmpty else { return [] }
        // Password-protected Office files: searchable by name with a lock note, not a parse error.
        let (locked, unlocked) = LockedFileDetector.partition(files)
        if !locked.isEmpty {
            return locked.map(LockedFileDetector.lockedResult) + (try await parseBatch(files: unlocked, maxChars: maxChars))
        }
        guard FileManager.default.isExecutableFile(atPath: bunPath) else {
            throw KordocRunnerError.binaryNotFound(bunPath)
        }
        guard FileManager.default.fileExists(atPath: workerScriptPath) else {
            throw KordocRunnerError.workerScriptNotFound(workerScriptPath)
        }

        // Old Word (.doc) and RTF go to macOS textutil: kordoc reads OLE files as HWP and fails.
        if files.contains(where: LegacyDocExtractor.handles) {
            let legacy = await LegacyDocExtractor.extractAll(files.filter(LegacyDocExtractor.handles), maxChars: maxChars)
            return legacy + (try await parseBatch(files: files.filter { !LegacyDocExtractor.handles($0) }, maxChars: maxChars))
        }

        let payload: [String: Any] = [
            "files": files,
            "maxChars": maxChars
        ]
        let inputData = try JSONSerialization.data(withJSONObject: payload)
        let workerDir = URL(fileURLWithPath: workerScriptPath).deletingLastPathComponent()

        return try await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: bunPath)
            process.arguments = [workerScriptPath]
            process.currentDirectoryURL = workerDir
            process.qualityOfService = .utility

            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:\(env["PATH"] ?? "")"
            process.environment = env

            let stdinPipe = Pipe()
            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardInput = stdinPipe
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            try process.run()
            KordocProcessRegistry.shared.add(process)
            defer { KordocProcessRegistry.shared.remove(process) }

            stdinPipe.fileHandleForWriting.write(inputData)
            try? stdinPipe.fileHandleForWriting.close()

            let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()

            let decoder = JSONDecoder()
            var results: [KordocWorkerResult] = []
            if let text = String(data: stdoutData, encoding: .utf8) {
                for line in text.split(whereSeparator: \.isNewline) {
                    guard let lineData = line.data(using: .utf8),
                          let decoded = try? decoder.decode(KordocWorkerResult.self, from: lineData)
                    else { continue }
                    results.append(decoded)
                }
            }

            if process.terminationStatus != 0 && results.isEmpty {
                let errText = String(data: stderrData, encoding: .utf8) ?? ""
                throw KordocRunnerError.executionFailed(process.terminationStatus, errText.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            // kordoc reports encrypted PDF / XLS / HWP itself: keep those searchable by name too.
            return results.map(LockedFileDetector.relabelIfLocked)
        }.value
    }
}
