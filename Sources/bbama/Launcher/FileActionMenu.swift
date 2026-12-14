import AppKit
import SwiftUI

/// State of the ⌘K action menu shown over the launcher.
@MainActor
final class FileActionMenuModel: ObservableObject {
    enum Mode: Equatable {
        case actions
        case openWith([OpenWithApps.App])
        case rename
    }

    @Published var target: FileActionTarget?
    @Published var mode: Mode = .actions
    @Published var actions: [FileAction] = []
    @Published var highlighted: Int = 0
    @Published var trashArmed = false
    @Published var renameText = ""
    @Published var renameError: String?

    var isOpen: Bool { target != nil }

    var itemCount: Int {
        switch mode {
        case .actions: actions.count
        case .openWith(let apps): apps.count
        case .rename: 0
        }
    }

    func open(_ target: FileActionTarget) {
        self.target = target
        actions = FileAction.actions(for: target, fileExists: FileManager.default.fileExists(atPath: target.path))
        mode = .actions
        highlighted = 0
        trashArmed = false
        renameError = nil
    }

    func close() {
        target = nil
        mode = .actions
        trashArmed = false
        renameError = nil
    }

    func move(_ delta: Int) {
        guard itemCount > 0 else { return }
        highlighted = (highlighted + delta + itemCount) % itemCount
        trashArmed = false
    }

    /// ⎋ / ←: back out one level.
    func back() {
        switch mode {
        case .actions: close()
        case .openWith, .rename:
            let index = actions.firstIndex(of: mode == .rename ? .rename : .openWith) ?? 0
            mode = .actions
            highlighted = index
            renameError = nil
        }
    }
}

/// Overlay that draws the menu and owns its keyboard handling while the launcher is key.
struct FileActionMenuOverlay: View {
    @ObservedObject var state: AppState
    @ObservedObject var model: FileActionMenuModel

    var body: some View {
        ZStack {
            if model.isOpen {
                Color.black.opacity(0.18)
                    .contentShape(Rectangle())
                    .onTapGesture { closeAndRefocus() }
                FileActionMenuCard(model: model, perform: perform(_:), launch: openWith(_:), commitRename: commitRename)
                    .transition(.opacity.combined(with: .scale(scale: 0.97)))
            }
        }
        .animation(.easeOut(duration: 0.1), value: model.isOpen)
        .background(FileActionKeyMonitor(state: state, model: model, onPerform: { perform(model.actions[$0]) }, onLaunch: openWith(_:), onClose: closeAndRefocus))
    }

    // MARK: - Actions

    private func perform(_ action: FileAction) {
        guard let target = model.target else { return }
        if (action == .trash || action == .rename) && !target.canModify {
            closeAndRefocus()
            return
        }
        let url = target.url
        switch action {
        case .open, .reveal:
            model.close()
            state.activateSelectedIfSame(path: target.path, revealInFinder: action == .reveal)
        case .openWith:
            let apps = OpenWithApps.list(
                candidates: NSWorkspace.shared.urlsForApplications(toOpen: url),
                defaultApp: NSWorkspace.shared.urlForApplication(toOpen: url)
            )
            if apps.isEmpty {
                state.aiStatusText = "이 파일을 열 수 있는 앱이 없습니다"
            } else {
                model.mode = .openWith(apps)
                model.highlighted = 0
            }
        case .copyFile:
            FileClipboard.copy(url)
            state.aiStatusText = "파일 복사됨 · 카톡·슬랙·Finder에서 ⌘V"
            model.close()
            state.onRequestHideLauncher?()
        case .copyPath:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(target.path, forType: .string)
            state.aiStatusText = "경로 복사됨"
            closeAndRefocus()
        case .largeType:
            model.close()
            state.onRequestHideLauncher?()
            LargeTypeController.shared.show(target.displayName)
        case .rename:
            model.renameText = FileRename.split(target.displayName).base
            model.renameError = nil
            model.mode = .rename
        case .trash:
            guard model.trashArmed else {
                model.trashArmed = true
                return
            }
            NSWorkspace.shared.recycle([url]) { _, error in
                Task { @MainActor in
                    if let error {
                        state.aiStatusText = "휴지통으로 옮기지 못했습니다: \(error.localizedDescription)"
                    } else {
                        state.aiStatusText = "휴지통으로 이동함: \(target.displayName)"
                        state.dropRowsAfterFileAction(path: target.path)
                    }
                }
            }
            closeAndRefocus()
        case .share:
            let anchor = NSApp.keyWindow?.contentView
            model.close()
            if let anchor {
                let picker = NSSharingServicePicker(items: [url])
                let rect = NSRect(x: anchor.bounds.midX - 1, y: anchor.bounds.midY, width: 2, height: 2)
                picker.show(relativeTo: rect, of: anchor, preferredEdge: .minY)
            }
        }
    }

    private func openWith(_ app: OpenWithApps.App) {
        guard let target = model.target else { return }
        model.close()
        NSWorkspace.shared.open([target.url], withApplicationAt: app.url, configuration: NSWorkspace.OpenConfiguration())
        state.onRequestHideLauncher?()
    }

    private func commitRename() {
        guard let target = model.target else { return }
        switch FileRename.validate(newBase: model.renameText, original: target.url) {
        case .invalid(let message):
            model.renameError = message
        case .unchanged:
            model.back()
        case .rename(let dest):
            guard target.canModify else {
                model.renameError = "파일이 변경되었습니다. 다시 선택하세요"
                return
            }
            do {
                try FileManager.default.moveItem(at: target.url, to: dest)
                state.aiStatusText = "이름 바꿈: \(dest.lastPathComponent)"
                state.dropRowsAfterFileAction(path: target.path)
                closeAndRefocus()
            } catch {
                model.renameError = "이름을 바꾸지 못했습니다: \(error.localizedDescription)"
            }
        }
    }

    private func closeAndRefocus() {
        model.close()
        FileActionKeyMonitor.focusSearchField()
    }
}

extension AppState {
    /// Opens / reveals the selected row, but only if it is still the file the menu was opened for.
    func activateSelectedIfSame(path: String, revealInFinder: Bool) {
        guard rows.indices.contains(selectedIndex), rows[selectedIndex].filePath == path else { return }
        activateSelected(revealInFinder: revealInFinder)
    }

    /// After a rename or trash the indexed path is gone: drop it from the visible list right away,
    /// then search again once the file watcher (3s debounce) has re-indexed.
    func dropRowsAfterFileAction(path: String) {
        rows.removeAll { $0.filePath == path }
        if selectedIndex >= rows.count { selectedIndex = max(0, rows.count - 1) }
        for delay in [4.0, 9.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.onQueryChanged(self.query)
            }
        }
    }

    /// The target of the action menu for the selected row (documents and apps only).
    var selectedFileActionTarget: FileActionTarget? {
        guard rows.indices.contains(selectedIndex) else { return nil }
        let row = rows[selectedIndex]
        guard let path = row.filePath else { return nil }
        var isApp = false
        if case .instant(.app) = row { isApp = true }
        return FileActionTarget(path: path, isApp: isApp)
    }
}

struct FileActionMenuCard: View {
    @ObservedObject var model: FileActionMenuModel
    let perform: (FileAction) -> Void
    let launch: (OpenWithApps.App) -> Void
    let commitRename: () -> Void
    @FocusState private var renameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().opacity(0.3)
            content
            Divider().opacity(0.3)
            footer
        }
        .frame(width: 340)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
        .shadow(color: .black.opacity(0.25), radius: 18, y: 6)
    }

    private var header: some View {
        HStack(spacing: 10) {
            if let target = model.target {
                Image(nsImage: NSWorkspace.shared.icon(forFile: target.path))
                    .resizable()
                    .frame(width: 26, height: 26)
                VStack(alignment: .leading, spacing: 1) {
                    Text(target.displayName)
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(headerSubtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var headerSubtitle: String {
        switch model.mode {
        case .actions: "동작 선택"
        case .openWith: "다른 앱으로 열기"
        case .rename: "이름 바꾸기"
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.mode {
        case .actions:
            VStack(spacing: 2) {
                ForEach(Array(model.actions.enumerated()), id: \.element.id) { idx, action in
                    actionRow(action, selected: idx == model.highlighted)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            model.highlighted = idx
                            perform(action)
                        }
                }
            }
            .padding(6)
        case .openWith(let apps):
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(Array(apps.enumerated()), id: \.element.id) { idx, app in
                        appRow(app, selected: idx == model.highlighted)
                            .contentShape(Rectangle())
                            .onTapGesture { launch(app) }
                    }
                }
                .padding(6)
            }
            .frame(maxHeight: 300)
        case .rename:
            renameEditor
        }
    }

    private func actionRow(_ action: FileAction, selected: Bool) -> some View {
        let armed = action == .trash && model.trashArmed
        return HStack(spacing: 10) {
            Image(systemName: action.symbol)
                .font(.system(size: 12.5, weight: .medium))
                .frame(width: 20)
                .foregroundStyle(action == .trash ? Color.red : Color.primary.opacity(0.8))
            VStack(alignment: .leading, spacing: 1) {
                Text(armed ? "한 번 더 ↩ 누르면 휴지통으로 이동" : action.title)
                    .font(.system(size: 12.5, weight: armed ? .bold : .medium))
                    .foregroundStyle(armed ? Color.red : Color.primary)
                if selected && !armed {
                    Text(action.detail)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, selected ? 6 : 5)
        .background(selected ? Color.accentColor.opacity(0.18) : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func appRow(_ app: OpenWithApps.App, selected: Bool) -> some View {
        HStack(spacing: 10) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: app.url.path))
                .resizable()
                .frame(width: 20, height: 20)
            Text(app.name)
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)
            if app.isDefault {
                Text("기본")
                    .font(.system(size: 9.5, weight: .semibold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.primary.opacity(0.08))
                    .clipShape(Capsule())
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(selected ? Color.accentColor.opacity(0.18) : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var renameEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                TextField("새 이름", text: $model.renameText)
                    .textFieldStyle(.roundedBorder)
                    .focused($renameFocused)
                    .onSubmit(commitRename)
                let ext = FileRename.split(model.target?.displayName ?? "").ext
                if !ext.isEmpty {
                    Text(".\(ext)")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                }
            }
            if let err = model.renameError {
                Text(err)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.red)
            }
        }
        .padding(12)
        .onAppear { DispatchQueue.main.async { renameFocused = true } }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            switch model.mode {
            case .rename:
                hint("↩", "바꾸기")
                hint("⎋", "취소")
            default:
                hint("↑↓", "이동")
                hint("↩", "실행")
                hint("⎋", model.mode == .actions ? "닫기" : "뒤로")
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private func hint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 3) {
            Text(key)
                .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(Color.primary.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 4))
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
    }
}

/// Local key monitor: ⌘K (or → at the end of the query) opens the menu; while it is open the
/// arrows, ↩ and ⎋ drive the menu instead of the result list. Typing goes to the rename field.
private struct FileActionKeyMonitor: NSViewRepresentable {
    let state: AppState
    let model: FileActionMenuModel
    let onPerform: (Int) -> Void
    let onLaunch: (OpenWithApps.App) -> Void
    let onClose: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        context.coordinator.parent = self
        context.coordinator.install()
        return PassThroughView()
    }

    /// Sits in the launcher's overlay only to own the key monitor; never takes mouse clicks.
    final class PassThroughView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.parent = self
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.remove()
    }

    /// Gives the keyboard back to the launcher's search field after the menu closes.
    @MainActor static func focusSearchField() {
        guard let window = NSApp.windows.first(where: { $0 is LauncherPanel && $0.isVisible }),
              let root = window.contentView else { return }
        func find(_ view: NSView) -> NSTextField? {
            if let tf = view as? NSTextField, tf.isEditable, !tf.isHidden, tf.placeholderString?.hasPrefix("앱") == true { return tf }
            for sub in view.subviews { if let hit = find(sub) { return hit } }
            return nil
        }
        if let field = find(root) {
            window.makeFirstResponder(field)
            if let editor = field.currentEditor() as? NSTextView {
                editor.selectedRange = NSRange(location: editor.string.utf16.count, length: 0)
            }
        }
    }

    @MainActor
    final class Coordinator {
        var parent: FileActionKeyMonitor?
        private var monitor: Any?

        func install() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                return self.handle(event)
            }
        }

        func remove() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        private func handle(_ event: NSEvent) -> NSEvent? {
            guard let parent, NSApp.keyWindow is LauncherPanel else { return event }
            let model = parent.model
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let editor = NSApp.keyWindow?.firstResponder as? NSTextView
            let composing = editor?.hasMarkedText() ?? false

            if !model.isOpen {
                let opens: Bool
                if FileActionKeys.isMenuToggle(keyCode: event.keyCode, flags: flags) {
                    opens = true
                } else if let editor, editor.isFieldEditor {
                    // → on a folder row enters the folder instead (FolderBrowseKeyMonitor); ⌘K still opens the menu.
                    opens = parent.state.selectedFolderPathForBrowse == nil && FileActionKeys.rightArrowOpensMenu(
                        keyCode: event.keyCode, flags: flags, selection: editor.selectedRange,
                        textLength: editor.string.utf16.count, hasMarkedText: composing)
                } else {
                    opens = false
                }
                guard opens, let target = parent.state.selectedFileActionTarget else { return event }
                model.open(target)
                return nil
            }

            if FileActionKeys.isMenuToggle(keyCode: event.keyCode, flags: flags) {
                parent.onClose()
                return nil
            }

            if model.mode == .rename {
                // ↩ is handled by the field's onSubmit (after the IME commits); ⎋ cancels.
                if event.keyCode == 53 && !composing {
                    model.back()
                    return nil
                }
                return event
            }

            switch event.keyCode {
            case 125: model.move(1)
            case 126: model.move(-1)
            case 36, 76:
                guard !event.isARepeat else { return nil }
                switch model.mode {
                case .actions where model.actions.indices.contains(model.highlighted):
                    parent.onPerform(model.highlighted)
                case .openWith(let apps) where apps.indices.contains(model.highlighted):
                    parent.onLaunch(apps[model.highlighted])
                default: break
                }
            case 53, 123:
                if model.mode == .actions { parent.onClose() } else { model.back() }
            default:
                // Keep shortcuts such as ⌘Q working; swallow typing so the query underneath stays put.
                if flags.contains(.command) { return event }
            }
            return nil
        }
    }
}
