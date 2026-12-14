import Foundation

struct FfiResponse<T: Decodable>: Decodable {
    let ok: Bool
    let data: T?
    let error: String?
}

struct ScanConfigDTO: Codable, Sendable {
    var extra_excluded_dirs: [String]
    var extra_included_dirs: [String]
    var disabled_default_excludes: [String]
    var allowed_extensions: [String]
    var max_file_size_bytes: UInt64
}

struct ScanDiffResultDTO: Codable, Sendable {
    let native_files: [String]
    let kordoc_files: [String]
    let deleted_paths: [String]
    /// Cloud online-only files: index by name/path only (reading them would download them).
    let placeholder_files: [String]?
    let unchanged_count: Int
    let scanned_total: Int
}

struct SectionInputDTO: Codable, Sendable {
    let heading_path: String
    let content: String
    let has_table: Bool
}

struct ParsedDocInputDTO: Codable, Sendable {
    let path: String
    let home_path: String
    let title: String?
    let toc: [String]
    let has_tables: Bool
    let preview: String
    let sections: [SectionInputDTO]
}

struct ParseFailureInputDTO: Codable, Sendable {
    let path: String
    let home_path: String
    let error: String
}

struct UpsertResultDTO: Codable, Sendable {
    let doc_id: Int64
    let card_reused_from_hash: Bool
}

struct PendingCardDocDTO: Codable, Sendable {
    let doc_id: Int64
    let filename: String
    let folder_path: String
    let ext: String
    let mtime_date: String
    let toc_text: String
    let preview_text: String
    let content_hash: String
}

struct EntityInputDTO: Codable, Sendable {
    let kind: String
    let name: String
}

struct MemoryCardInputDTO: Codable, Sendable {
    let doc_id: Int64
    let one_line_summary: String
    let colloquial_tags: [String]
    let doc_type: String
    let period_hint: String
    let entities: [EntityInputDTO]
}

struct SaveMemoryCardsRequestDTO: Codable, Sendable {
    let provider: String
    let cards: [MemoryCardInputDTO]
}

struct AppEntryInputDTO: Codable, Sendable {
    let name: String
    let localized_name: String?
    let path: String
    let bundle_id: String
    let launch_count: Int64
}

struct InstantSearchRequestDTO: Codable, Sendable {
    let query: String
    /// Local offset so the core resolves `오늘` / `이번달` filters on the user's calendar.
    var utc_offset_secs: Int? = TimeZone.current.secondsFromGMT()
    let apps: [AppEntryInputDTO]
    /// Collapse byte-identical copies into one row (other locations come back in `duplicates`).
    var collapse_duplicates: Bool = DuplicateCollapsePreference.isEnabled
    let limit: Int
    /// Also return matching folders (`kind: "folder"`); follows Settings › 폴더도 검색 결과에 보여주기.
    var include_folders: Bool = FolderSearchPreference.isEnabled
}

enum InstantItemDTO: Decodable, Sendable, Identifiable {
    case calculator(expression: String, result: String, score: Double)
    /// Calculator-like helper row with its own look (맞춤법, 글자 수, 한/영, 단위). ↩ copies `result`.
    case tool(kind: InstantToolKind, expression: String, result: String, score: Double)
    case app(name: String, displayName: String, path: String, bundleId: String, score: Double)
    /// A folder holding indexed documents. `parentPath` is relative to home (`~` for the home folder).
    case folder(path: String, name: String, parentPath: String, docCount: Int, score: Double)
    case document(
        docId: Int64,
        path: String,
        filename: String,
        folderPath: String,
        ext: String,
        mtime: Double,
        summary: String?,
        snippet: String?,
        score: Double
    )

    var id: String {
        switch self {
        case .calculator(let expr, let res, _): return "calc:\(expr)=\(res)"
        case .tool(let kind, let expr, let res, _): return "tool:\(kind.rawValue):\(expr)=\(res)"
        case .app(_, _, let path, _, _): return "app:\(path)"
        case .folder(let path, _, _, _, _): return "folder:\(path)"
        case .document(let docId, _, _, _, _, _, _, _, _): return "doc:\(docId)"
        }
    }

    private enum CodingKeys: String, CodingKey {
        case kind, expression, result, score, tool
        case name, display_name, path, bundle_id
        case parent_path, doc_count
        case doc_id, filename, folder_path, ext, mtime, summary, snippet
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(String.self, forKey: .kind)
        switch kind {
        case "calculator":
            self = .calculator(
                expression: try c.decode(String.self, forKey: .expression),
                result: try c.decode(String.self, forKey: .result),
                score: try c.decode(Double.self, forKey: .score)
            )
        case "tool":
            let expression = try c.decode(String.self, forKey: .expression)
            let result = try c.decode(String.self, forKey: .result)
            let score = try c.decode(Double.self, forKey: .score)
            let raw = (try? c.decodeIfPresent(String.self, forKey: .tool)) ?? nil
            if let kind = raw.flatMap(InstantToolKind.init(rawValue:)) {
                self = .tool(kind: kind, expression: expression, result: result, score: score)
            } else {
                self = .calculator(expression: expression, result: result, score: score)
            }
        case "app":
            self = .app(
                name: try c.decode(String.self, forKey: .name),
                displayName: try c.decode(String.self, forKey: .display_name),
                path: try c.decode(String.self, forKey: .path),
                bundleId: try c.decode(String.self, forKey: .bundle_id),
                score: try c.decode(Double.self, forKey: .score)
            )
        case "folder":
            self = .folder(
                path: try c.decode(String.self, forKey: .path),
                name: try c.decode(String.self, forKey: .name),
                parentPath: (try? c.decodeIfPresent(String.self, forKey: .parent_path)) ?? "",
                docCount: (try? c.decodeIfPresent(Int.self, forKey: .doc_count)) ?? 0,
                score: (try? c.decodeIfPresent(Double.self, forKey: .score)) ?? 0
            )
        case "document":
            self = .document(
                docId: try c.decode(Int64.self, forKey: .doc_id),
                path: try c.decode(String.self, forKey: .path),
                filename: try c.decode(String.self, forKey: .filename),
                folderPath: try c.decode(String.self, forKey: .folder_path),
                ext: try c.decode(String.self, forKey: .ext),
                mtime: try c.decode(Double.self, forKey: .mtime),
                summary: try c.decodeIfPresent(String.self, forKey: .summary),
                snippet: try c.decodeIfPresent(String.self, forKey: .snippet),
                score: try c.decode(Double.self, forKey: .score)
            )
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: c,
                debugDescription: "Unknown instant item kind: \(kind)"
            )
        }
    }
}

struct InstantSearchResponseDTO: Decodable, Sendable {
    let items: [InstantItemDTO]
    /// Active filter chips (absent when the query has no filter tokens).
    let filters: [SearchFilterChipDTO]?
    let suggest_ai: Bool
    /// Shown doc id (as a JSON string key) -> other locations of the same file. Absent when none.
    let duplicates: [String: [DuplicateCopyDTO]]?
    let duplicate_counts: [String: Int]?
    let elapsed_ms: Double
}

struct AiMatchEntryDTO: Codable, Sendable {
    let doc_id: Int64
    let confidence: Double
    let reason: String
}

struct AiCacheStoreRequestDTO: Codable, Sendable {
    let query: String
    let provider: String
    let model: String
    let matches: [AiMatchEntryDTO]
}

struct AiCacheLookupResponseDTO: Codable, Sendable {
    let hit: Bool
    let catalog_version: Int64
    let matches: [AiMatchEntryDTO]
}

struct AiCandidatesResponseDTO: Codable, Sendable {
    let catalog_version: Int64
    let total_docs: Int64
    let is_full_catalog: Bool
    let today_date: String
    let stable_catalog_text: String
    let fts_hint_doc_ids: [Int64]
    let graph_hint_doc_ids: [Int64]
    let candidate_ids: [Int64]
    let candidate_count: Int
}

struct DocumentSummaryDTO: Codable, Sendable {
    let doc_id: Int64
    let path: String
    let filename: String
    let folder_path: String
    let ext: String
    let mtime: Double
    let one_line_summary: String?
    let toc_text: String?
}

struct CoreStatsDTO: Codable, Sendable {
    let total_documents: Int64
    let ok_documents: Int64
    let failed_documents: Int64
    let memory_card_count: Int64
    let pending_card_count: Int64
    let graph_node_count: Int64
    let graph_edge_count: Int64
    let catalog_version: Int64
    let ai_cache_entries: Int64
    let ai_cache_total_hits: Int64
    let hash_card_reuses: Int64
    let db_size_bytes: UInt64

    static let empty = CoreStatsDTO(
        total_documents: 0,
        ok_documents: 0,
        failed_documents: 0,
        memory_card_count: 0,
        pending_card_count: 0,
        graph_node_count: 0,
        graph_edge_count: 0,
        catalog_version: 1,
        ai_cache_entries: 0,
        ai_cache_total_hits: 0,
        hash_card_reuses: 0,
        db_size_bytes: 0
    )
}

struct FailedDocumentDTO: Codable, Sendable, Identifiable {
    var id: String { path }
    let path: String
    let filename: String
    let folder_path: String
    let error: String
    let indexed_at: Double
}

struct DocumentTextSectionDTO: Codable, Sendable, Equatable {
    let heading: String
    let content: String
}

/// Stored extracted text of one document (`bbama_get_document_text`).
struct DocumentTextDTO: Codable, Sendable, Equatable {
    let found: Bool
    let doc_id: Int64
    let path: String
    let filename: String
    let folder_path: String
    let ext: String
    let mtime: Double
    let mtime_date: String
    let toc_text: String
    let parse_status: String
    let parse_error: String?
    let sections: [DocumentTextSectionDTO]
    let returned_chars: Int
    let total_chars: Int
    let truncated: Bool
}
