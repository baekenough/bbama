import Darwin
import Foundation

/// One folder's entries, read without recursion and without opening any file.
struct FolderBrowseListing: Sendable {
    let directory: String
    /// Sorted (folders first, then by name).
    let entries: [FolderBrowseEntry]
    /// More than `FolderBrowseLogic.listingCap` items: only the first ones were read.
    let truncated: Bool
    /// Set when the folder could not be read (permissions, removed, ...).
    let error: String?
    let loadedAt: Date
}

enum FolderBrowseLister {
    /// True for cloud "online-only" placeholders (SF_DATALESS). lstat only, which never starts a download.
    static func isOnlineOnly(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return st.st_flags & 0x4000_0000 != 0 // SF_DATALESS
    }

    /// Lists `directory` (hidden items and package contents skipped). Uses URL resource values and lstat only.
    /// `isOnlineOnly` is injectable for tests.
    static func list(
        _ directory: String,
        cap: Int = FolderBrowseLogic.listingCap,
        isOnlineOnly: (String) -> Bool = FolderBrowseLister.isOnlineOnly
    ) -> FolderBrowseListing {
        // The enumerator does not descend into a symlinked root (e.g. ~/OneDrive → ~/Library/CloudStorage/…).
        let url = URL(fileURLWithPath: directory, isDirectory: true).resolvingSymlinksInPath()
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .contentModificationDateKey]
        var readError: Error?
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: keys,
            options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, error in
                readError = error
                return true
            }
        ) else {
            return FolderBrowseListing(directory: directory, entries: [], truncated: false,
                                       error: "폴더를 읽을 수 없어요", loadedAt: Date())
        }
        var entries: [FolderBrowseEntry] = []
        var truncated = false
        for case let item as URL in enumerator {
            if entries.count >= cap {
                truncated = true
                break
            }
            let values = try? item.resourceValues(forKeys: Set(keys))
            let isDirectory = values?.isDirectory ?? false
            let isPackage = values?.isPackage ?? false
            // Keep the folder as the user named it (e.g. through a symlink such as ~/OneDrive), not the resolved path.
            let path = (directory as NSString).appendingPathComponent(item.lastPathComponent)
            entries.append(FolderBrowseEntry(
                path: path,
                name: item.lastPathComponent.precomposedStringWithCanonicalMapping,
                isFolder: isDirectory && !isPackage,
                isOnlineOnly: !isDirectory && isOnlineOnly(path),
                modified: values?.contentModificationDate
            ))
        }
        let error: String? = (entries.isEmpty && readError != nil)
            ? "폴더를 읽을 수 없어요 (권한이 없거나 옮겨졌을 수 있어요)"
            : nil
        return FolderBrowseListing(directory: directory, entries: FolderBrowseLogic.sorted(entries),
                                   truncated: truncated, error: error, loadedAt: Date())
    }
}

/// Turns listed entries into launcher result items, so the existing rows, ⌘K actions, drag-out, ⌘C and Quick Look
/// work on them unchanged.
enum FolderBrowseRows {
    /// Note shown for online-only files instead of a summary.
    static let onlineOnlyNote = "☁︎ 온라인 전용 · 열면 내려받아요"

    /// Browsed files are not looked up in the index, so they carry negative ids (index ids start at 1).
    /// `LauncherRow.documentId` maps these to nil: no stored-text preview, no open count.
    static func isBrowseDocId(_ id: Int64) -> Bool { id < 0 }

    /// Folder rows use `docCount` -1 (the row then shows no document count).
    static let noDocCount = -1

    static func items(for listing: FolderBrowseListing, filter: String, home: String) -> [InstantItemDTO] {
        // Ids follow the unfiltered order so a row keeps its id while the filter changes.
        var idByPath: [String: Int64] = [:]
        for (i, entry) in listing.entries.enumerated() { idByPath[entry.path] = -Int64(i + 1) }
        let label = FolderBrowseLogic.rowParentLabel(listing.directory, home: home)
        let shown = FolderBrowseLogic.filtered(listing.entries, by: filter).prefix(FolderBrowseLogic.displayCap)
        return shown.map { entry in
            if entry.isFolder {
                return .folder(path: entry.path, name: entry.name, parentPath: label, docCount: noDocCount, score: 0)
            }
            return .document(
                docId: idByPath[entry.path] ?? -1,
                path: entry.path,
                filename: entry.name,
                folderPath: label,
                ext: (entry.name as NSString).pathExtension.lowercased(),
                mtime: entry.modified?.timeIntervalSince1970 ?? 0,
                summary: entry.isOnlineOnly ? onlineOnlyNote : nil,
                snippet: nil,
                score: 0
            )
        }
    }
}
