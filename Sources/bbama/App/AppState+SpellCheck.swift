import AppKit
import Foundation

extension AppState {
    /// A bare keyword can be an intermediate step while typing. Never upload the clipboard.
    func spellCheckRows(for parsed: SpellCheckQuery) -> [LauncherRow] {
        let engine = parsed.engine(for: settingsStore.settings.spellCheckEngine)
        let text: String
        switch parsed.source {
        case .typed:
            text = parsed.text
        case .clipboard:
            text = (SystemClipboardPasteboard().readCapture().text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty {
                SpellCheckService.shared.cancelPending()
                aiStatusText = "맞춤법: 검사할 문장을 뒤에 쓰거나, 글을 복사한 뒤 「맞춤법」만 입력하세요"
                return []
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
            return []
        case .failed(let message)?:
            aiStatusText = message
            return []
        case .done(let result)?:
            made = SpellCheckRows.make(result, fromClipboard: parsed.source == .clipboard)
        case nil:
            return []
        }
        return made.map { .instant(.tool(kind: .spellCheck, expression: $0.label, result: $0.value, score: 2000)) }
    }
}
