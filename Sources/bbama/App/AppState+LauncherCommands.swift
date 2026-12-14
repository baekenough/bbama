import AppKit
import Foundation

extension AppState {
    /// Adds rows from the launcher command providers (system commands, running apps, Shortcuts).
    /// `.top` rows go above local results (below explicit AI results and the web-search row);
    /// `.beforeAITrigger` rows go below local results.
    func withCommandRows(_ rows: [LauncherRow], for trimmed: String) -> [LauncherRow] {
        guard !trimmed.isEmpty else { return rows }
        let env = LauncherCommandEnvironment(
            toggleValues: settingsStore.settings.launcherCommands,
            refreshQuery: { [weak self] in
                guard let self else { return }
                self.onQueryChanged(self.query)
            }
        )
        var top: [LauncherRow] = []
        var late: [LauncherRow] = []
        for provider in LauncherCommandRegistry.providers {
            for group in provider.commandGroups(for: trimmed, env: env) {
                let made = group.commands.map { LauncherRow.command($0) }
                switch group.placement {
                case .top: top.append(contentsOf: made)
                case .beforeAITrigger: late.append(contentsOf: made)
                }
            }
        }
        return LauncherCommandPlacing.place(
            rows,
            top: top,
            late: late,
            isAITrigger: { if case .aiTrigger = $0 { return true }; return false },
            staysAboveTop: { row in
                if case .aiDocument = row { return true }
                if case .webSearch = row { return true }
                return false
            }
        )
    }

    /// ↩ on a command row. ⌥↩ runs the alternate variant when there is one.
    func runLauncherCommand(_ command: LauncherCommand, alternate: Bool = false) {
        let confirm = alternate ? command.alternate?.confirmText : command.confirmText
        if confirm != nil {
            // Clicking a row may show the prompt, but a double-click cannot confirm it.
            let event = NSApp.currentEvent
            let keyboard = event?.type == .keyDown && event?.isARepeat == false
            guard LauncherCommandArming.shared.shouldRun(
                id: command.id, alternate: alternate, query: query, canConfirm: keyboard
            ) else { return }
        } else {
            LauncherCommandArming.shared.reset()
        }
        let context = LauncherCommandContext(
            query: query,
            log: { [weak self] message, isError in self?.addLog(message, isError: isError) },
            setStatus: { [weak self] text in self?.aiStatusText = text },
            hideLauncher: { [weak self] in self?.onRequestHideLauncher?() },
            refresh: { [weak self] in
                guard let self else { return }
                self.onQueryChanged(self.query)
            }
        )
        if alternate, let alt = command.alternate {
            alt.perform(context)
        } else {
            command.perform(context)
        }
    }
}
