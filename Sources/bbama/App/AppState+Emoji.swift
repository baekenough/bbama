import AppKit

extension AppState {
    /// Rows for an emoji query (":하트", ":heart", ":" for recent ones), or nil when the query is not one.
    func emojiRows(for trimmed: String) -> [LauncherRow]? {
        guard let text = EmojiQuery.parse(trimmed) else { return nil }
        return EmojiSearch.search(text, recent: RecentEmoji.load()).map { .emoji($0) }
    }

    /// ↩ pastes the emoji into the app that was in front before the launcher; ⌘↩ only copies it.
    func activateEmoji(_ match: EmojiMatch, paste: Bool) {
        RecentEmoji.record(match.emoji)
        switch EmojiPaste.insert(match.emoji, paste: paste, hideLauncher: { onRequestHideLauncher?() }) {
        case .pasteRequested:
            addLog("이모지 붙여넣기: \(match.emoji)")
        case .copied:
            aiStatusText = "\(match.emoji) 복사됨 · ⌘V로 붙여넣기"
        case .copiedNeedsAccessibility:
            aiStatusText = "\(match.emoji) 복사됨 · 자동 붙여넣기는 손쉬운 사용 권한이 필요합니다"
            addLog("이모지를 복사했습니다. 자동 붙여넣기는 손쉬운 사용 권한이 필요합니다 (⌘V로 붙여넣기).")
        }
    }
}

/// Puts text on the pasteboard and, when allowed, pastes it into the app the user came from.
@MainActor
enum EmojiPaste {
    enum Outcome: Equatable { case pasteRequested, copied, copiedNeedsAccessibility }

    /// The app that was in front when the launcher opened (bbama activates itself to take keyboard focus).
    private(set) static var previousApp: NSRunningApplication?

    /// Called right before the launcher activates bbama.
    static func capturePreviousApp() {
        previousApp = nil
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        previousApp = front
    }

    static func insert(_ text: String, paste: Bool, hideLauncher: () -> Void) -> Outcome {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        let written = pasteboard.changeCount
        hideLauncher()
        guard paste else { return .copied }
        guard AXIsProcessTrusted() else { return .copiedNeedsAccessibility }
        guard let target = previousApp, !target.isTerminated, target.activate() else { return .copied }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            guard pasteboard.changeCount == written, !target.isTerminated,
                  NSWorkspace.shared.frontmostApplication == target else { return }
            postCommandV(to: target.processIdentifier)
        }
        return .pasteRequested
    }

    private static func postCommandV(to pid: pid_t) {
        let source = CGEventSource(stateID: .combinedSessionState)
        let vKey: CGKeyCode = 9 // kVK_ANSI_V
        let down = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.postToPid(pid)
        up?.postToPid(pid)
    }
}
