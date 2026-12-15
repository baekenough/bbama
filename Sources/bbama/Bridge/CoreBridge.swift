import CBbamaCore
import Foundation

enum CoreBridgeError: LocalizedError {
    case openFailed(String)
    case nullReturn
    case ffiError(String)
    case encodingError(String)

    var errorDescription: String? {
        switch self {
        case .openFailed(let path): return "SQLite DB를 열 수 없습니다: \(path)"
        case .nullReturn: return "Rust 코어에서 빈 응답을 반환했습니다."
        case .ffiError(let msg): return msg
        case .encodingError(let msg): return "인코딩 오류: \(msg)"
        }
    }
}

// A serial actor drops cancelled requests before they enter the synchronous
// FFI call. Detached tasks would keep doing work after their parent cancelled.
private actor InstantSearchQueue {
    func run(_ work: @Sendable () throws -> InstantSearchResponseDTO) throws -> InstantSearchResponseDTO {
        try Task.checkCancellation()
        return try work()
    }
}

/// Thread-safe bridge to Rust `BbamaCore`.
/// Rust uses separate WAL read/write SQLite connections + lock-free scanning,
/// so instant searches never block behind background indexing.
final class CoreBridge: @unchecked Sendable {
    private let handle: OpaquePointer
    private let searches = InstantSearchQueue()

    init(dbPath: String) throws {
        guard let ptr = dbPath.withCString({ bbama_open($0) }) else {
            throw CoreBridgeError.openFailed(dbPath)
        }
        self.handle = ptr
    }

    deinit {
        bbama_close(handle)
    }

    private func decodeCString<T: Decodable>(_ ptr: UnsafeMutablePointer<CChar>?, as type: T.Type) throws -> T {
        guard let ptr else {
            throw CoreBridgeError.nullReturn
        }
        defer { bbama_free_string(ptr) }
        let str = String(cString: ptr)
        guard let data = str.data(using: .utf8) else {
            throw CoreBridgeError.encodingError("Invalid UTF-8 from Rust core")
        }
        let envelope = try JSONDecoder().decode(FfiResponse<T>.self, from: data)
        if envelope.ok, let value = envelope.data {
            return value
        }
        throw CoreBridgeError.ffiError(envelope.error ?? "Unknown bbama-core error")
    }

    private func encodeJSON<T: Encodable>(_ value: T) throws -> String {
        let data = try JSONEncoder().encode(value)
        guard let str = String(data: data, encoding: .utf8) else {
            throw CoreBridgeError.encodingError("UTF-8 encoding failed")
        }
        return str
    }

    func scanDiff(rootPath: String, config: ScanConfigDTO) async throws -> ScanDiffResultDTO {
        try await Task.detached(priority: .utility) { [self] in
            let cfgJson = try self.encodeJSON(config)
            let ptr = rootPath.withCString { rPtr in
                cfgJson.withCString { cPtr in
                    bbama_scan_diff(self.handle, rPtr, cPtr)
                }
            }
            return try self.decodeCString(ptr, as: ScanDiffResultDTO.self)
        }.value
    }

    func indexNativeFile(filePath: String, homePath: String) async throws -> UpsertResultDTO {
        try await Task.detached(priority: .utility) { [self] in
            let ptr = filePath.withCString { fPtr in
                homePath.withCString { hPtr in
                    bbama_index_native_file(self.handle, fPtr, hPtr)
                }
            }
            return try self.decodeCString(ptr, as: UpsertResultDTO.self)
        }.value
    }

    func upsertParsedDocument(_ doc: ParsedDocInputDTO) async throws -> UpsertResultDTO {
        try await Task.detached(priority: .utility) { [self] in
            let json = try self.encodeJSON(doc)
            let ptr = json.withCString { bbama_upsert_parsed_doc(self.handle, $0) }
            return try self.decodeCString(ptr, as: UpsertResultDTO.self)
        }.value
    }

    func markParseFailed(_ failure: ParseFailureInputDTO) async throws {
        try await Task.detached(priority: .utility) { [self] in
            let json = try self.encodeJSON(failure)
            let ptr = json.withCString { bbama_mark_parse_failed(self.handle, $0) }
            _ = try self.decodeCString(ptr, as: Bool.self)
        }.value
    }

    func deleteDocument(path: String) async throws -> Bool {
        try await Task.detached(priority: .utility) { [self] in
            let ptr = path.withCString { bbama_delete_document(self.handle, $0) }
            return try self.decodeCString(ptr, as: Bool.self)
        }.value
    }

    /// `excludedDirs`: absolute folders whose documents must never be sent to AI (skipped by the core).
    func getPendingCardBatch(limit: Int32 = 15, excludedDirs: [String] = []) async throws -> [PendingCardDocDTO] {
        try await Task.detached(priority: .utility) { [self] in
            let dirsJSON = try self.encodeJSON(excludedDirs)
            let ptr = dirsJSON.withCString { bbama_get_pending_card_batch(self.handle, limit, $0) }
            return try self.decodeCString(ptr, as: [PendingCardDocDTO].self)
        }.value
    }

    func saveMemoryCards(_ req: SaveMemoryCardsRequestDTO) async throws -> Int {
        try await Task.detached(priority: .utility) { [self] in
            let json = try self.encodeJSON(req)
            let ptr = json.withCString { bbama_save_memory_cards(self.handle, $0) }
            return try self.decodeCString(ptr, as: Int.self)
        }.value
    }

    func instantSearch(_ req: InstantSearchRequestDTO) async throws -> InstantSearchResponseDTO {
        let res = try await searches.run { [self] in
            let json = try self.encodeJSON(req)
            let ptr = json.withCString { bbama_instant_search(self.handle, $0) }
            return try self.decodeCString(ptr, as: TolerantInstantSearchResponse.self).response
        }
        try Task.checkCancellation()
        await DuplicateCopiesStore.shared.absorb(res)
        return res
    }

    func lookupAICache(query: String, provider: String, model: String) async throws -> AiCacheLookupResponseDTO {
        try await Task.detached(priority: .userInitiated) { [self] in
            let ptr = query.withCString { qPtr in
                provider.withCString { pPtr in
                    model.withCString { mPtr in
                        bbama_lookup_ai_cache(self.handle, qPtr, pPtr, mPtr)
                    }
                }
            }
            return try self.decodeCString(ptr, as: AiCacheLookupResponseDTO.self)
        }.value
    }

    func storeAICache(_ req: AiCacheStoreRequestDTO) async throws {
        try await Task.detached(priority: .utility) { [self] in
            let json = try self.encodeJSON(req)
            let ptr = json.withCString { bbama_store_ai_cache(self.handle, $0) }
            _ = try self.decodeCString(ptr, as: Bool.self)
        }.value
    }

    func clearAICache() async throws {
        try await Task.detached(priority: .utility) { [self] in
            let ptr = bbama_clear_ai_cache(self.handle)
            _ = try self.decodeCString(ptr, as: Bool.self)
        }.value
    }

    func collectAICandidates(query: String, maxCandidates: Int32 = 60, excludedDirs: [String] = []) async throws -> AiCandidatesResponseDTO {
        try await Task.detached(priority: .userInitiated) { [self] in
            let dirsJSON = try self.encodeJSON(excludedDirs)
            let ptr = query.withCString { q in
                dirsJSON.withCString { d in bbama_collect_ai_candidates(self.handle, q, maxCandidates, d) }
            }
            return try self.decodeCString(ptr, as: AiCandidatesResponseDTO.self)
        }.value
    }

    func getDocumentsByIds(_ ids: [Int64]) async throws -> [DocumentSummaryDTO] {
        try await Task.detached(priority: .userInitiated) { [self] in
            let json = try self.encodeJSON(ids)
            let ptr = json.withCString { bbama_get_documents_by_ids(self.handle, $0) }
            return try self.decodeCString(ptr, as: [DocumentSummaryDTO].self)
        }.value
    }

    /// Stored text of one indexed document for the in-launcher preview.
    /// `maxChars <= 0` uses the core's default cap.
    func getDocumentText(docId: Int64, maxChars: Int32 = 0) async throws -> DocumentTextDTO {
        try await Task.detached(priority: .userInitiated) { [self] in
            let ptr = bbama_get_document_text(self.handle, docId, maxChars)
            return try self.decodeCString(ptr, as: DocumentTextDTO.self)
        }.value
    }

    func recordOpen(docId: Int64) async throws {
        try await Task.detached(priority: .utility) { [self] in
            let ptr = bbama_record_open(self.handle, docId)
            _ = try self.decodeCString(ptr, as: Bool.self)
        }.value
    }

    func getStats() async throws -> CoreStatsDTO {
        try await Task.detached(priority: .utility) { [self] in
            let ptr = bbama_get_stats(self.handle)
            return try self.decodeCString(ptr, as: CoreStatsDTO.self)
        }.value
    }

    func getFailedDocuments(limit: Int32 = 50) async throws -> [FailedDocumentDTO] {
        try await Task.detached(priority: .utility) { [self] in
            let ptr = bbama_get_failed_documents(self.handle, limit)
            return try self.decodeCString(ptr, as: [FailedDocumentDTO].self)
        }.value
    }

    func maintainIndex(force: Bool) async throws -> Bool {
        try await Task.detached(priority: .background) { [self] in
            let ptr = bbama_maintain_index(self.handle, force ? 1 : 0)
            return try self.decodeCString(ptr, as: Bool.self)
        }.value
    }

    func resetIndex() async throws {
        try await Task.detached(priority: .utility) { [self] in
            let ptr = bbama_reset_index(self.handle)
            _ = try self.decodeCString(ptr, as: Bool.self)
        }.value
    }
}
