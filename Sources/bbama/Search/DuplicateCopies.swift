import Foundation
import os

/// Current value of Settings → 「같은 파일은 한 줄로 묶기」, readable from any thread so the instant
/// search request picks it up without threading the setting through every caller.
enum DuplicateCollapsePreference {
    private static let state = OSAllocatedUnfairLock(initialState: true)

    static var isEnabled: Bool { state.withLock { $0 } }

    static func set(_ enabled: Bool) {
        state.withLock { $0 = enabled }
    }
}

/// Another location of a document whose content is byte-identical to a shown result row.
/// The core collapses such copies into one row (best-ranked copy) and returns the rest here.
struct DuplicateCopyDTO: Codable, Sendable, Hashable {
    let doc_id: Int64
    let path: String
    let filename: String
    let folder_path: String
    let mtime: Double
}

/// Other locations per shown doc id, filled from instant search responses.
/// Keyed by doc id (a fact about the file, not the query), so late responses for an old query can only
/// add correct entries; the map is trimmed when it grows.
@MainActor
final class DuplicateCopiesStore: ObservableObject {
    static let shared = DuplicateCopiesStore()

    @Published private(set) var copiesByDocId: [Int64: [DuplicateCopyDTO]] = [:]

    @Published private var counts: [Int64: Int] = [:]

    private static let maxEntries = 400

    func absorb(_ response: InstantSearchResponseDTO) {
        let shownIds = response.items.compactMap { item -> Int64? in
            if case .document(let docId, _, _, _, _, _, _, _, _) = item { return docId }
            return nil
        }
        guard !shownIds.isEmpty else { return }
        var next = copiesByDocId
        var totals = counts
        if next.count > Self.maxEntries {
            next.removeAll(keepingCapacity: true)
            totals.removeAll(keepingCapacity: true)
        }
        let incoming = DuplicateCopies.parse(response.duplicates)
        for id in shownIds {
            // A shown row with no entry means "no other copies (now)": clear stale data for it.
            next[id] = incoming[id]
            totals[id] = incoming[id].map { response.duplicate_counts?[String(id)] ?? $0.count }
        }
        if totals != counts { counts = totals }
        if next != copiesByDocId { copiesByDocId = next }
    }

    func count(for docId: Int64) -> Int { counts[docId] ?? 0 }

    func copies(for docId: Int64) -> [DuplicateCopyDTO] {
        copiesByDocId[docId] ?? []
    }
}

enum DuplicateCopies {
    /// JSON object keys are strings ("123"); convert to doc ids, dropping anything malformed.
    static func parse(_ raw: [String: [DuplicateCopyDTO]]?) -> [Int64: [DuplicateCopyDTO]] {
        var out: [Int64: [DuplicateCopyDTO]] = [:]
        for (key, list) in raw ?? [:] {
            guard let id = Int64(key), !list.isEmpty else { continue }
            out[id] = list
        }
        return out
    }

    static func badgeText(count: Int) -> String {
        "외 \(count.groupedString)곳"
    }

    /// Tooltip: one line per other location (folder breadcrumb / file name when it differs).
    static func tooltip(shownFilename: String, copies: [DuplicateCopyDTO], total: Int) -> String {
        var lines = ["같은 내용의 파일이 \(total.groupedString)곳 더 있어요 (⌥↩로 골라 열기)"]
        for c in copies.prefix(8) {
            lines.append("• " + locationLabel(c, shownFilename: shownFilename))
        }
        if total > 8 { lines.append("… 외 \((total - 8).groupedString)곳") }
        return lines.joined(separator: "\n")
    }

    static func locationLabel(_ copy: DuplicateCopyDTO, shownFilename: String) -> String {
        let folder = copy.folder_path.isEmpty ? "~" : copy.folder_path.replacingOccurrences(of: "/", with: " › ")
        return copy.filename == shownFilename ? folder : "\(folder) › \(copy.filename)"
    }

    static func dateLabel(_ mtime: Double) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ko_KR")
        f.dateFormat = "yyyy.MM.dd HH:mm"
        return f.string(from: Date(timeIntervalSince1970: mtime))
    }

    /// Menu entries: the shown copy first, then the others (already newest first from the core).
    static func menuEntries(
        shown: (docId: Int64, path: String, filename: String, folderPath: String, mtime: Double),
        copies: [DuplicateCopyDTO]
    ) -> [DuplicateCopyDTO] {
        let first = DuplicateCopyDTO(
            doc_id: shown.docId, path: shown.path, filename: shown.filename,
            folder_path: shown.folderPath, mtime: shown.mtime
        )
        return [first] + copies.filter { $0.doc_id != shown.docId }
    }
}
