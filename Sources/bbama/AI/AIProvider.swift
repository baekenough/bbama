import Foundation

enum AIProviderError: LocalizedError {
    case binaryNotFound(String)
    case processFailed(Int32, String)
    case invalidJSON(String)
    case cancelled
    case invalidGatewayURL(String)

    var errorDescription: String? {
        switch self {
        case .invalidGatewayURL(let reason): return "게이트웨이 주소(Base URL)가 올바르지 않습니다: \(reason)"
        case .binaryNotFound(let p): return "AI CLI 바이너리를 찾을 수 없습니다: \(p)"
        case .processFailed(let code, let err): return "AI CLI 실행 실패(exit \(code)): \(err)"
        case .invalidJSON(let detail): return "AI 응답 JSON 파싱 실패: \(detail)"
        case .cancelled: return "AI 요청이 취소되었습니다."
        }
    }
}

struct AIRankedMatchesResponse: Codable, Sendable {
    let matches: [AiMatchEntryDTO]
}

struct AIMemoryCardBatchResponse: Codable, Sendable {
    let cards: [MemoryCardInputDTO]
}

struct AIPingResponse: Codable, Sendable {
    let ok: Bool
    let message: String
}

protocol AIProvider: Sendable {
    var kind: AIProviderKind { get }
    func completeJSON<T: Decodable & Sendable>(
        systemPrompt: String,
        userPrompt: String,
        jsonSchema: String,
        model: String?,
        timeout: TimeInterval
    ) async throws -> T
}

enum AIProviderFactory {
    static func make(from settings: BbamaSettings) -> any AIProvider {
        switch settings.provider {
        case .claude:
            return ClaudeCLIProvider(binaryPath: settings.claudeCLIPath, baseURL: settings.claudeBaseURL)
        case .codex:
            return CodexCLIProvider(binaryPath: settings.codexCLIPath, baseURL: settings.codexBaseURL)
        }
    }
}

/// Validation for the optional per-provider gateway address (Base URL).
/// The value ends up in a child-process environment variable (claude) or a `-c key="value"` TOML override (codex),
/// so it is restricted to a plain printable-ASCII http(s) URL without credentials, quotes, or backslashes.
enum AIGatewayURL {
    /// Korean error message when `raw` is non-empty and invalid; nil when empty or valid.
    static func validationError(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        for scalar in trimmed.unicodeScalars {
            guard (0x21...0x7E).contains(scalar.value) else {
                return "공백·한글·제어 문자 없이 영문 주소만 입력해 주세요."
            }
            if scalar == "\"" || scalar == "\\" || scalar == "`" {
                return "따옴표나 역슬래시는 사용할 수 없습니다."
            }
        }
        guard let comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return "http:// 또는 https:// 로 시작하는 주소여야 합니다."
        }
        guard let host = comps.host, !host.isEmpty else {
            return "호스트가 없는 주소입니다."
        }
        if comps.user != nil || comps.password != nil {
            return "주소에 사용자 이름·비밀번호를 넣을 수 없습니다."
        }
        return nil
    }

    /// Trimmed URL when set and valid, nil when empty. Throws when non-empty but invalid so nothing is sent to a wrong endpoint.
    static func resolved(_ raw: String) throws -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let reason = validationError(trimmed) {
            throw AIProviderError.invalidGatewayURL(reason)
        }
        return trimmed
    }
}

/// Shared clean working directory so neither Claude nor Codex accidentally loads random project CLAUDE.md / git state (preserves Prompt Cache!).
enum IsolatedAIWorkspace {
    static func ensureDirectory() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bbama-ai-cwd", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// `overrides` is empty unless the user configured a gateway address; only those exact keys are added.
    static func cleanEnvironment(overrides: [String: String] = [:]) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let basePath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        if let existing = env["PATH"], !existing.isEmpty {
            env["PATH"] = "\(basePath):\(existing)"
        } else {
            env["PATH"] = basePath
        }
        for (key, value) in overrides {
            env[key] = value
        }
        return env
    }
}

struct ProcessRunResult: Sendable {
    let exitCode: Int32
    let stdout: String
    let stderr: String
}

/// Runs a CLI subprocess with immediate SIGTERM on Swift Task cancellation.
func runCancellableProcess(
    executablePath: String,
    arguments: [String],
    stdinText: String,
    timeout: TimeInterval,
    environmentOverrides: [String: String] = [:]
) async throws -> ProcessRunResult {
    guard FileManager.default.isExecutableFile(atPath: executablePath) else {
        throw AIProviderError.binaryNotFound(executablePath)
    }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: executablePath)
    process.arguments = arguments
    process.currentDirectoryURL = IsolatedAIWorkspace.ensureDirectory()
    process.environment = IsolatedAIWorkspace.cleanEnvironment(overrides: environmentOverrides)
    process.qualityOfService = .userInitiated

    let stdinPipe = Pipe()
    let stdoutPipe = Pipe()
    let stderrPipe = Pipe()
    process.standardInput = stdinPipe
    process.standardOutput = stdoutPipe
    process.standardError = stderrPipe

    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ProcessRunResult, Error>) in
            let lock = NSLock()
            nonisolated(unsafe) var finished = false
            let finishOnce: @Sendable (Result<ProcessRunResult, Error>) -> Void = { result in
                lock.lock()
                defer { lock.unlock() }
                guard !finished else { return }
                finished = true
                continuation.resume(with: result)
            }

            nonisolated(unsafe) let timeoutItem = DispatchWorkItem {
                if process.isRunning {
                    process.terminate()
                }
                finishOnce(.failure(AIProviderError.processFailed(-1, "요청 시간 초과(\(Int(timeout))초)")))
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timeoutItem)

            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try process.run()
                    if let data = stdinText.data(using: .utf8) {
                        stdinPipe.fileHandleForWriting.write(data)
                    }
                    try? stdinPipe.fileHandleForWriting.close()

                    // Drain stderr concurrently to avoid pipe buffer deadlock
                    let stderrGroup = DispatchGroup()
                    nonisolated(unsafe) var stderrData = Data()
                    stderrGroup.enter()
                    DispatchQueue.global(qos: .utility).async {
                        stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                        stderrGroup.leave()
                    }

                    let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    stderrGroup.wait()
                    process.waitUntilExit()
                    timeoutItem.cancel()

                    if Task.isCancelled {
                        finishOnce(.failure(AIProviderError.cancelled))
                        return
                    }

                    let outStr = String(data: stdoutData, encoding: .utf8) ?? ""
                    let errStr = String(data: stderrData, encoding: .utf8) ?? ""
                    finishOnce(.success(ProcessRunResult(exitCode: process.terminationStatus, stdout: outStr, stderr: errStr)))
                } catch {
                    timeoutItem.cancel()
                    finishOnce(.failure(error))
                }
            }
        }
    } onCancel: {
        if process.isRunning {
            process.terminate()
        }
    }
}

/// Prompt templates engineered for maximum Claude/Codex Prefix Prompt Cache hit rates.
enum AIPromptLibrary {
    // Block 1 (Immutable): never embed timestamps, filenames, or queries here!
    static let naturalSearchSystemPrompt = """
    너는 사용자의 맥북 로컬 문서를 찾아주는 초정밀 문서 검색기(bbama)다.
    사용자가 모호한 자연어("그때 그 문서 뭐더라~")로 질문하면, 제공된 로컬 문서 카탈로그에서 가장 관련성 높은 문서를 최대 5개 찾아 JSON으로 반환한다.

    규칙:
    1. 반드시 카탈로그에 존재하는 doc_id만 반환하라.
    2. 파일명이 무의미해도 폴더 경로, 수정일, 요약, 일상어 태그, 목차를 종합해 의미적으로 매칭하라.
    3. 어휘 불일치(예: "보안 감사" ↔ "정보보호 실태점검", "돈 쓰는 계획" ↔ "세출예산안")를 적극적으로 연결하라.
    4. confidence는 0.0~1.0 사이 값으로 가장 확실한 문서를 1순위에 배치하라.
    5. reason은 사용자가 한눈에 알아볼 수 있는 한국어 1줄 근거(최대 45자)로 작성하라.
    6. 관련 문서가 전혀 없으면 matches를 빈 배열 []로 반환하라.
    """

    static let naturalSearchSchema = """
    {"type":"object","properties":{"matches":{"type":"array","maxItems":5,"items":{"type":"object","properties":{"doc_id":{"type":"integer"},"confidence":{"type":"number"},"reason":{"type":"string"}},"required":["doc_id","confidence","reason"],"additionalProperties":false}}},"required":["matches"],"additionalProperties":false}
    """

    // Block 2 (Stable Catalog sorted by doc_id ASC + day-granularity date) -> Block 3 (Dynamic Query at the very end)
    /// `maskSensitive`: replace personal / financial IDs (주민·사업자·법인·계좌·카드·전화번호, 이메일) in the
    /// catalog and the query with tokens such as [주민번호] before the prompt leaves this Mac.
    static func buildNaturalSearchUserPrompt(candidates: AiCandidatesResponseDTO, query: String, maskSensitive: Bool) -> String {
        let scrub: (String) -> String = { maskSensitive ? SensitiveDataMasker.mask($0) : $0 }
        let ftsHints = candidates.fts_hint_doc_ids.prefix(15).map(String.init).joined(separator: ",")
        let graphHints = candidates.graph_hint_doc_ids.prefix(15).map(String.init).joined(separator: ",")
        return """
        [기준 날짜]
        \(candidates.today_date)

        [로컬 문서 카탈로그 (doc_id 고정 정렬, 총 \(candidates.candidate_count)건)]
        \(scrub(candidates.stable_catalog_text))

        [로컬 인덱스 힌트]
        FTS 상위 doc_id: [\(ftsHints)]
        그래프 연관 doc_id: [\(graphHints)]

        [사용자 질문]
        \(scrub(query))
        """
    }

    // Block 1 (Immutable across all 15-doc card batches -> Prompt Cache hits from batch #2 onward!)
    static let memoryCardSystemPrompt = """
    너는 로컬 문서의 '기억 카드'를 생성하는 색인기다.
    나중에 사용자가 파일명을 까먹고 일상어로 기억을 더듬어 찾을 때 바로 걸리도록 각 문서의 요약·별칭·엔티티를 추출한다.

    규칙:
    1. one_line_summary: 문서 핵심 내용을 일상적인 한국어 1문장(최대 70자)으로 요약.
    2. colloquial_tags: 문서 본문에 없더라도 사용자가 나중에 떠올릴 법한 일상어/동의어/연상 키워드 5~8개.
       (예: "정보보호 실태점검" → ["보안감사", "보안점검", "해킹대응", "정보보안"])
    3. doc_type: 견적서, 보고서, 회의록, 기획안, 계약서, 신청서, 매뉴얼, 메모, 표/데이터 등 짧은 분류명.
    4. period_hint: 문서 내용·파일명·수정일에서 추정되는 시기(예: "2025-H2", "2025-09", 모르면 "").
    5. entities: 문서에 등장하는 핵심 인물(person), 기관/회사(org), 프로젝트/사업(project), 주제(topic) 최대 6개.
    6. 입력된 모든 doc_id에 대해 빠짐없이 카드를 생성하라.
    """

    static let memoryCardSchema = """
    {"type":"object","properties":{"cards":{"type":"array","items":{"type":"object","properties":{"doc_id":{"type":"integer"},"one_line_summary":{"type":"string"},"colloquial_tags":{"type":"array","items":{"type":"string"}},"doc_type":{"type":"string"},"period_hint":{"type":"string"},"entities":{"type":"array","items":{"type":"object","properties":{"kind":{"type":"string","enum":["person","org","project","topic"]},"name":{"type":"string"}},"required":["kind","name"],"additionalProperties":false}}},"required":["doc_id","one_line_summary","colloquial_tags","doc_type","period_hint","entities"],"additionalProperties":false}}},"required":["cards"],"additionalProperties":false}
    """

    /// `maskSensitive`: every text field (파일명, 폴더, 목차, 본문 발췌) goes through `SensitiveDataMasker`.
    /// The excerpt is masked before it is shortened, so a number is never cut in half and then missed.
    static func buildMemoryCardUserPrompt(batch: [PendingCardDocDTO], maskSensitive: Bool) -> String {
        let scrub: (String) -> String = { maskSensitive ? SensitiveDataMasker.mask($0) : $0 }
        var lines: [String] = ["아래 문서 목록에 대한 기억 카드를 JSON으로 생성하라.\n"]
        for doc in batch {
            var preview = doc.preview_text.replacingOccurrences(of: "\n", with: " ")
            if maskSensitive {
                // The stored excerpt may itself end mid-number.
                preview = SensitiveDataMasker.dropTrailingPartialNumber(scrub(preview))
            }
            let cleanPreview = preview.prefix(550)
            lines.append("""
            ---
            doc_id: \(doc.doc_id)
            파일명: \(scrub(doc.filename))
            폴더: \(scrub(doc.folder_path))
            수정일: \(doc.mtime_date)
            목차: \(scrub(doc.toc_text))
            본문 발췌: \(cleanPreview)
            """)
        }
        return lines.joined(separator: "\n")
    }

    static let pingSchema = """
    {"type":"object","properties":{"ok":{"type":"boolean"},"message":{"type":"string"}},"required":["ok","message"],"additionalProperties":false}
    """
}
