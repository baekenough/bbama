import AppKit

extension AppState {
    /// ⌘L: show the search-field selection, the selected row or the query in huge type.
    /// ⇧⌘L always shows the whole query.
    func showLargeType(selection: String?, queryOnly: Bool) {
        let rowText = (!queryOnly && rows.indices.contains(selectedIndex)) ? rows[selectedIndex].largeTypeText : nil
        let text = queryOnly
            ? LargeTypeText.prepare(query)
            : LargeTypeText.choose(selection: selection, row: rowText, query: query)
        guard let text else { return }
        onRequestHideLauncher?()
        LargeTypeController.shared.show(text)
    }
}

extension LauncherRow {
    /// Text that ⌘L ("크게 보기") shows for this row. Uses `if case` (not a full switch) so result kinds added
    /// later still compile; they fall back to the query.
    var largeTypeText: String? {
        if case .instant(let item) = self {
            if case .calculator(_, let result, _) = item { return result }
            if case .tool(_, _, let result, _) = item { return result }
            if case .app(_, let displayName, _, _, _) = item { return displayName }
            if case .folder(_, let name, _, _, _) = item { return name }
            if case .document(_, _, let filename, _, _, _, _, _, _) = item { return filename }
            return nil
        }
        if case .aiDocument(let doc) = self { return doc.filename }
        if case .clipboard(let entry) = self {
            return entry.kind == .text ? entry.text : entry.files.map { ($0 as NSString).lastPathComponent }.joined(separator: "\n")
        }
        if case .webSearch(let match) = self { return match.text }
        if case .aiTrigger(let query, _) = self { return query }
        return nil
    }
}
