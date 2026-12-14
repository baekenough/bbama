import AppKit
import Foundation

extension AppState {
    /// "맞춤법 <문장>" (or "맞춤법" alone = clipboard text) adds the corrected sentence and individual fixes
    /// as 「맞춤법」 rows (↩ copies). Checks run after a short pause in typing and never block it; when one
    /// finishes, the launcher re-runs the current query to show the result.
    func withSpellCheckRows(_ rows: [LauncherRow], for trimmed: String) -> [LauncherRow] {
        let engine = settingsStore.settings.spellCheckEngine
        guard engine != .off, let parsed = SpellCheckQuery.parse(trimmed) else {
            SpellCheckService.shared.cancelPending()
            return rows
        }
        let text: String
        switch parsed.source {
        case .typed:
            text = parsed.text
        case .clipboard:
            text = (NSPasteboard.general.string(forType: .string) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty {
                aiStatusText = "맞춤법: 검사할 문장을 뒤에 쓰거나, 글을 복사한 뒤 「맞춤법」만 입력하세요"
                return rows
            }
        }

        let state = SpellCheckService.shared.state(for: text, engine: engine) { [weak self] in
            guard let self else { return }
            let current = self.query.trimmingCharacters(in: .whitespacesAndNewlines)
            if SpellCheckQuery.parse(current) != nil { self.onQueryChanged(self.query) }
        }
        let made: [SpellCheckRow]
        switch state {
        case .checking?:
            aiStatusText = "\(engine.shortName) 맞춤법 검사 중…"
            return rows
        case .failed(let message)?:
            aiStatusText = message
            return rows
        case .done(let result)?:
            made = SpellCheckRows.make(result, fromClipboard: parsed.source == .clipboard)
        case nil:
            return rows
        }
        let spellRows: [LauncherRow] = made.map { .instant(.tool(kind: .spellCheck, expression: $0.label, result: $0.value, score: 2000)) }
        // Keep explicit AI results and a web-search row on top so Enter keeps doing what it did before.
        let index = rows.firstIndex { row in
            switch row {
            case .aiDocument, .webSearch: return false
            default: return true
            }
        } ?? rows.count
        var out = rows
        out.insert(contentsOf: spellRows, at: index)
        return out
    }
}
