import AppKit
import SwiftUI

/// Current folder listing for launcher navigation (`~/…`, `/…`, or → on a folder row).
@MainActor
final class FolderBrowseStore: ObservableObject {
    static let shared = FolderBrowseStore()

    /// Folder of the current query, nil when the query is not a folder query.
    @Published private(set) var activeDirectory: String?
    @Published private(set) var listing: FolderBrowseListing?
    @Published private(set) var isLoading = false
    /// Rows shown after filtering (for the header count).
    @Published private(set) var shownCount = 0

    /// Folder name to select once the parent folder is listed (after ← / ⌫).
    var pendingSelectName: String?
    private var loadingDirectory: String?
    private var lastBuiltDirectory: String?

    /// Re-read a listed folder when it is reused after this long (picks up renames and new files).
    private static let refreshAfter: TimeInterval = 2

    func reset() {
        loadingDirectory = nil
        isLoading = false
        listing = nil
        setActive(nil, shown: 0)
    }

    fileprivate func listingIfFresh(for directory: String) -> (listing: FolderBrowseListing?, needsLoad: Bool) {
        guard let listing, listing.directory == directory else { return (nil, true) }
        return (listing, Date().timeIntervalSince(listing.loadedAt) > Self.refreshAfter)
    }

    fileprivate func load(_ directory: String, then apply: @escaping @MainActor () -> Void) {
        guard loadingDirectory != directory else { return }
        loadingDirectory = directory
        isLoading = listing?.directory != directory
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { FolderBrowseLister.list(directory) }.value
            guard let self, self.loadingDirectory == directory else { return }
            self.loadingDirectory = nil
            self.isLoading = false
            self.listing = result
            apply()
        }
    }

    fileprivate func setActive(_ directory: String?, shown: Int) {
        if activeDirectory != directory { activeDirectory = directory }
        if shownCount != shown { shownCount = shown }
        if directory == nil {
            lastBuiltDirectory = nil
            pendingSelectName = nil
        }
    }

    /// True the first time rows are built for `directory` (selection then starts at the top or at `pendingSelectName`).
    fileprivate func markBuilt(_ directory: String) -> Bool {
        defer { lastBuiltDirectory = directory }
        return lastBuiltDirectory != directory
    }
}

extension AppState {
    /// Replaces the result rows with the listed folder when the query is `~/…` or `/…` and names an existing folder.
    /// Returns false (normal search) otherwise, so other queries starting with "/" behave as before.
    func applyFolderBrowseRows(for trimmed: String) -> Bool {
        let store = FolderBrowseStore.shared
        let home = NSHomeDirectory()
        var isDir: ObjCBool = false
        guard let parsed = FolderBrowseLogic.parse(trimmed, home: home),
              FileManager.default.fileExists(atPath: parsed.directory, isDirectory: &isDir), isDir.boolValue else {
            store.setActive(nil, shown: 0)
            return false
        }
        let (listing, needsLoad) = store.listingIfFresh(for: parsed.directory)
        if needsLoad {
            store.load(parsed.directory) { [weak self] in
                guard let self else { return }
                let current = self.query.trimmingCharacters(in: .whitespacesAndNewlines)
                if FolderBrowseLogic.parse(current, home: home)?.directory == parsed.directory {
                    _ = self.applyFolderBrowseRows(for: current)
                }
            }
        }
        guard let listing else {
            store.setActive(parsed.directory, shown: 0)
            if !rows.isEmpty { rows = [] }
            selectedIndex = 0
            return true
        }
        let items = FolderBrowseRows.items(for: listing, filter: parsed.filter, home: home)
        let nextRows = items.map { LauncherRow.instant($0) }
        let previousID = rows.indices.contains(selectedIndex) ? rows[selectedIndex].id : nil
        rows = nextRows
        if store.markBuilt(parsed.directory) {
            let target = store.pendingSelectName
            store.pendingSelectName = nil
            selectedIndex = target.flatMap { name in
                items.firstIndex { if case .folder(_, let n, _, _, _) = $0 { return n == name } else { return false } }
            } ?? 0
        } else {
            selectedIndex = previousID.flatMap { id in nextRows.firstIndex { $0.id == id } } ?? 0
        }
        store.setActive(parsed.directory, shown: nextRows.count)
        return true
    }

    /// The selected row is a folder (a search result or a browsed folder): → enters it instead of opening ⌘K.
    var selectedFolderPathForBrowse: String? {
        guard rows.indices.contains(selectedIndex), case .instant(.folder(let path, _, _, _, _)) = rows[selectedIndex] else {
            return nil
        }
        return path
    }
}

/// Header above the browsed folder: breadcrumb, item count and the navigation keys.
struct FolderBrowseHeader: View {
    @ObservedObject var store = FolderBrowseStore.shared

    var body: some View {
        if let directory = store.activeDirectory {
            HStack(spacing: 6) {
                Image(systemName: "folder.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.blue)
                Text(FolderBrowseLogic.breadcrumb(directory, home: NSHomeDirectory()).joined(separator: " › "))
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.head)
                Text(statusText(directory))
                    .font(.system(size: 11))
                    .foregroundStyle(store.listing?.error != nil ? Color.orange : Color.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text("→ 들어가기 · ← 위로 · ↩ 열기")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                    .fixedSize()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.blue.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(.horizontal, 2)
            .padding(.bottom, 4)
        }
    }

    private func statusText(_ directory: String) -> String {
        guard let listing = store.listing, listing.directory == directory else {
            return store.isLoading ? "· 불러오는 중…" : ""
        }
        if let error = listing.error { return "· \(error)" }
        if listing.entries.isEmpty { return "· 빈 폴더" }
        if store.shownCount == 0 { return "· 일치하는 항목 없음" }
        var text = "· \(store.shownCount.groupedString)개"
        if store.shownCount < listing.entries.count { text += " / 전체 \(listing.entries.count.groupedString)개" }
        if listing.truncated { text += " (앞 \(FolderBrowseLogic.listingCap.groupedString)개만 읽음)" }
        return text
    }
}

/// → / ← / ⌫ in the search field for folder navigation. Suspended while the ⌘K menu is open.
struct FolderBrowseKeyMonitor: NSViewRepresentable {
    let state: AppState
    let isSuspended: Bool

    func makeCoordinator() -> Coordinator { Coordinator(state: state) }

    func makeNSView(context: Context) -> NSView {
        context.coordinator.isSuspended = isSuspended
        context.coordinator.install()
        return NSView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.state = state
        context.coordinator.isSuspended = isSuspended
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.remove()
    }

    @MainActor
    final class Coordinator {
        var state: AppState
        var isSuspended = false
        private var monitor: Any?

        init(state: AppState) { self.state = state }

        func install() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                return self.handle(event)
            }
        }

        func remove() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func handle(_ event: NSEvent) -> NSEvent? {
            guard !isSuspended, state.textPreview == nil, NSApp.keyWindow is LauncherPanel,
                  let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.isFieldEditor else { return event }
            let key: FolderBrowseKey
            switch event.keyCode {
            case 124: key = .right
            case 123: key = .left
            case 51: key = .delete
            case 36, 76:
                // Enter in an empty folder must not start an AI search for the path text.
                if FolderBrowseStore.shared.activeDirectory != nil && state.rows.isEmpty { return nil }
                return event
            default: return event
            }
            let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
            let action = FolderBrowseLogic.route(
                key: key,
                query: editor.string,
                selection: editor.selectedRange,
                hasMarkedText: editor.hasMarkedText(),
                hasModifiers: !flags.isEmpty,
                selectedFolderPath: state.selectedFolderPathForBrowse,
                home: NSHomeDirectory()
            )
            switch action {
            case .passThrough:
                return event
            case .enter(let query):
                FolderBrowseStore.shared.pendingSelectName = nil
                replace(editor, with: query)
                return nil
            case .parent(let query, let selectName):
                FolderBrowseStore.shared.pendingSelectName = selectName
                replace(editor, with: query)
                return nil
            }
        }

        /// Edits the field in place (keeps focus), then lets the field's own change handling update the query.
        private func replace(_ editor: NSTextView, with text: String) {
            editor.string = text
            editor.selectedRange = NSRange(location: text.utf16.count, length: 0)
            editor.didChangeText()
        }
    }
}
