import Foundation

struct RankedAIDocument: Identifiable, Sendable {
    var id: String { "ai:\(docId)" }
    let docId: Int64
    let path: String
    let filename: String
    let folderPath: String
    let ext: String
    let mtime: Double
    let confidence: Double
    let reason: String
    let fromCache: Bool
}

struct NaturalSearchOutcome: Sendable {
    let documents: [RankedAIDocument]
    let fromCache: Bool
    let elapsedMs: Double
    let candidateCount: Int
    let isFullCatalog: Bool
}

struct SearchOrchestrator: Sendable {
    private let core: CoreBridge

    init(core: CoreBridge) {
        self.core = core
    }

    func instantSearch(query: String, apps: [AppEntryInputDTO], limit: Int = 12) async throws -> InstantSearchResponseDTO {
        let req = InstantSearchRequestDTO(query: query, apps: apps, limit: limit)
        return try await core.instantSearch(req)
    }

    func naturalSearch(
        query: String,
        settings: BbamaSettings,
        currentSettings: @MainActor @Sendable () -> BbamaSettings,
        bypassCache: Bool = false
    ) async throws -> NaturalSearchOutcome {
        let started = ContinuousClock.now
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return NaturalSearchOutcome(documents: [], fromCache: false, elapsedMs: 0, candidateCount: 0, isFullCatalog: true)
        }

        let canCache = settings.aiExcludedDirsExpanded.isEmpty
        let providerName = settings.aiCacheProviderKey + (settings.maskSensitiveForAI ? "#masked" : "#plain")
        let modelName = settings.activeSearchModel

        // 1. Check local SQLite AI search cache first (0 tokens, <1ms!)
        if canCache && !bypassCache {
            let cached = try await core.lookupAICache(query: trimmed, provider: providerName, model: modelName)
            if cached.hit {
                let docs = try await hydrateMatches(cached.matches, fromCache: true)
                let elapsed = elapsedMs(since: started)
                return NaturalSearchOutcome(
                    documents: docs,
                    fromCache: true,
                    elapsedMs: elapsed,
                    candidateCount: docs.count,
                    isFullCatalog: false
                )
            }
        }

        // 2. Collect Prompt-Cache-friendly (`doc_id ASC`) candidate catalog from Rust core
        let candidates = try await core.collectAICandidates(
            query: trimmed,
            maxCandidates: 30,
            excludedDirs: settings.aiExcludedDirsExpanded
        )
        guard candidates.candidate_count > 0 else {
            return NaturalSearchOutcome(documents: [], fromCache: false, elapsedMs: elapsedMs(since: started), candidateCount: 0, isFullCatalog: true)
        }

        // 3. Call user's selected CLI (Claude Code or Codex)
        let provider = AIProviderFactory.make(from: settings)
        let userPrompt = AIPromptLibrary.buildNaturalSearchUserPrompt(
            candidates: candidates,
            query: trimmed,
            maskSensitive: settings.maskSensitiveForAI
        )
        try Task.checkCancellation()
        guard await currentSettings() == settings else { throw CancellationError() }
        let response: AIRankedMatchesResponse = try await provider.completeJSON(
            systemPrompt: AIPromptLibrary.naturalSearchSystemPrompt,
            userPrompt: userPrompt,
            jsonSchema: AIPromptLibrary.naturalSearchSchema,
            model: modelName.isEmpty ? nil : modelName,
            timeout: 45
        )

        try Task.checkCancellation()
        guard await currentSettings() == settings else { throw CancellationError() }
        let allowed = Set(candidates.candidate_ids)
        let matches = response.matches.filter { allowed.contains($0.doc_id) }
        if canCache {
            try? await core.storeAICache(AiCacheStoreRequestDTO(
                query: trimmed,
                provider: providerName,
                model: modelName,
                matches: matches
            ))
        }

        let docs = try await hydrateMatches(matches, fromCache: false)
        return NaturalSearchOutcome(
            documents: docs,
            fromCache: false,
            elapsedMs: elapsedMs(since: started),
            candidateCount: candidates.candidate_count,
            isFullCatalog: candidates.is_full_catalog
        )
    }

    private func hydrateMatches(_ matches: [AiMatchEntryDTO], fromCache: Bool) async throws -> [RankedAIDocument] {
        let ids = matches.map(\.doc_id)
        guard !ids.isEmpty else { return [] }
        let summaries = try await core.getDocumentsByIds(ids)
        let byId = Dictionary(uniqueKeysWithValues: summaries.map { ($0.doc_id, $0) })

        var out: [RankedAIDocument] = []
        for m in matches {
            guard let doc = byId[m.doc_id] else { continue }
            out.append(RankedAIDocument(
                docId: doc.doc_id,
                path: doc.path,
                filename: doc.filename,
                folderPath: doc.folder_path,
                ext: doc.ext,
                mtime: doc.mtime,
                confidence: m.confidence,
                reason: m.reason,
                fromCache: fromCache
            ))
        }
        return out
    }

    private func elapsedMs(since start: ContinuousClock.Instant) -> Double {
        let duration = start.duration(to: .now)
        return Double(duration.components.seconds) * 1000.0
            + Double(duration.components.attoseconds) / 1e15
    }
}
