import Foundation

extension AppState {
    /// Launcher rows for `;…` / `sn …` while snippets are on (nil = not a snippet query).
    func snippetRows(for trimmed: String) -> [LauncherRow]? {
        SnippetCenter.shared.launcherMatches(for: trimmed)?.map { .snippet($0) }
    }

    /// ↩ pastes the snippet into the previous app; ⌘↩ only copies it.
    func activateSnippet(_ match: SnippetMatch, copyOnly: Bool) {
        guard let snippet = match.snippet else { return }
        let outcome = SnippetCenter.shared.paste(snippet, copyOnly: copyOnly) { onRequestHideLauncher?() }
        switch outcome {
        case .pasteRequested: addLog("스니펫 붙여넣기: \(snippet.displayName)")
        case .copied: addLog("스니펫 복사됨: \(snippet.displayName)")
        case .copiedNeedsAccessibility:
            addLog("스니펫을 복사했습니다. 바로 붙여넣기는 손쉬운 사용 권한이 필요합니다 (⌘V로 붙여넣기).")
        case .unavailable: addLog("스니펫을 넣지 못했습니다")
        }
    }
}
