import Foundation

actor MemoryCardBuilder {
    private let core: CoreBridge
    private var isRunning = false
    private var cancelRequested = false

    init(core: CoreBridge) {
        self.core = core
    }

    func requestCancel() {
        cancelRequested = true
    }

    func buildAllPending(
        settings: BbamaSettings,
        currentSettings: @MainActor @Sendable () -> BbamaSettings,
        onProgress: @escaping @Sendable (String) -> Void,
        onBatchSaved: @escaping @Sendable () -> Void
    ) async -> String {
        guard !isRunning else { return "이미 기억 카드 생성이 진행 중입니다." }
        isRunning = true
        cancelRequested = false
        defer { isRunning = false }

        let provider = AIProviderFactory.make(from: settings)
        let batchSize = Int32(max(5, min(25, settings.cardBatchSize)))
        let model = settings.activeCardModel.isEmpty ? nil : settings.activeCardModel

        var totalSaved = 0
        var batchIndex = 0

        while !cancelRequested && !Task.isCancelled {
            do {
                let privacy = await currentSettings()
                let batch = try await core.getPendingCardBatch(
                    limit: batchSize,
                    excludedDirs: privacy.aiExcludedDirsExpanded
                )
                if batch.isEmpty {
                    break
                }
                batchIndex += 1
                onProgress("AI 기억 카드 생성 중 (배치 #\(batchIndex.groupedString), \(batch.count.groupedString)개 · \(settings.provider.shortName))…")

                let userPrompt = AIPromptLibrary.buildMemoryCardUserPrompt(
                    batch: batch,
                    maskSensitive: privacy.maskSensitiveForAI
                )
                guard !cancelRequested, !Task.isCancelled else { break }
                // A privacy change during selection invalidates this whole batch.
                let latest = await currentSettings()
                guard privacy.aiExcludedDirsExpanded == latest.aiExcludedDirsExpanded,
                      privacy.maskSensitiveForAI == latest.maskSensitiveForAI else { continue }
                let response: AIMemoryCardBatchResponse = try await provider.completeJSON(
                    systemPrompt: AIPromptLibrary.memoryCardSystemPrompt,
                    userPrompt: userPrompt,
                    jsonSchema: AIPromptLibrary.memoryCardSchema,
                    model: model,
                    timeout: 90
                )

                let allowed = Set(batch.map(\.doc_id))
                let cards = response.cards.filter { allowed.contains($0.doc_id) }
                if !cards.isEmpty {
                    let saved = try await core.saveMemoryCards(SaveMemoryCardsRequestDTO(
                        provider: settings.provider.rawValue,
                        cards: cards
                    ))
                    guard saved > 0 else { break }
                    totalSaved += saved
                    onBatchSaved()
                } else {
                    break
                }
            } catch {
                onProgress("기억 카드 오류")
                return "기억 카드 생성 중단 (\(totalSaved.groupedString)개 완료): \(error.localizedDescription)"
            }
        }

        onProgress("유휴 상태")
        if cancelRequested {
            return "기억 카드 생성 취소됨 (\(totalSaved.groupedString)개 완료)"
        }
        return totalSaved == 0
            ? "모든 문서의 기억 카드가 최신 상태입니다."
            : "기억 카드 \(totalSaved.groupedString)개 생성 완료 (\(batchIndex.groupedString)회 호출)"
    }
}
