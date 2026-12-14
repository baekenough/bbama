import Foundation

extension AppState {
    /// Launcher rows for `;…` (and `sn …` once a snippet exists); nil = not a snippet query.
    func snippetRows(for trimmed: String) -> [LauncherRow]? {
        SnippetCenter.shared.launcherMatches(for: trimmed)?.map { .snippet($0) }
    }

    /// ↩ pastes the snippet into the previous app (⌘↩ only copies it), saves a new one, or opens the settings.
    func activateSnippet(_ match: SnippetMatch, copyOnly: Bool) {
        switch match.kind {
        case .snippet(let snippet):
            let outcome = SnippetCenter.shared.paste(snippet, copyOnly: copyOnly) { onRequestHideLauncher?() }
            switch outcome {
            case .pasteRequested: addLog("스니펫 붙여넣기: \(snippet.displayName)")
            case .copied: addLog("스니펫 복사됨: \(snippet.displayName)")
            case .copiedNeedsAccessibility:
                addLog("스니펫을 복사했습니다. 바로 붙여넣기는 손쉬운 사용 권한이 필요합니다 (⌘V로 붙여넣기).")
            case .unavailable: addLog("스니펫을 넣지 못했습니다")
            }

        case .create(let keyword, let text):
            if SnippetCenter.shared.addDraft(keyword: keyword, text: text) != nil {
                addLog("스니펫 \(keyword) 저장했어요 · 이제 \(keyword) ↩로 붙여넣어요")
                onQueryChanged(query)   // the new snippet now shows in place of the "만들기" row
            } else {
                addLog("스니펫 \(keyword)를 저장하지 못했어요 (같은 키워드가 이미 있어요)", isError: true)
            }

        case .openSettings:
            onRequestHideLauncher?()
            SnippetSettingsOpener.open()
        }
    }
}
