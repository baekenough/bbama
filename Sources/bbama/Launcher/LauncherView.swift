import AppKit
import SwiftUI

struct LauncherView: View {
    @ObservedObject var state: AppState
    // ObservableObject instead of @State: the State macro plugin ships only with Xcode, and this build is CLT-only.
    @StateObject private var fileActions = FileActionMenuModel()
    @StateObject private var fieldBridge = SearchFieldBridge()

    var body: some View {
        VStack(spacing: 0) {
            searchHeader
            filterChipRow
            Rectangle()
                .fill(
                    LinearGradient(
                        colors: state.isAISearching
                            ? [.purple.opacity(0.6), .cyan.opacity(0.6), .purple.opacity(0.6)]
                            : [.primary.opacity(0.12), .primary.opacity(0.06)],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
                .frame(height: state.isAISearching ? 1.5 : 1)
                .animation(.easeInOut(duration: 0.25), value: state.isAISearching)
            if let preview = state.textPreview {
                TextPreviewPane(session: preview, onClose: { state.closeTextPreview() })
            } else {
                resultsList
            }
            Divider().opacity(0.28)
            footerBar
        }
        .frame(width: 700, height: 500)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.28),
                            Color.white.opacity(0.08),
                            Color.purple.opacity(state.isAISearching ? 0.35 : 0.08)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
        )
        .background(ShortcutMonitorView(state: state).disabled(fileActions.isOpen))
        .overlay(FileActionMenuOverlay(state: state, model: fileActions))
    }

    private var searchHeader: some View {
        HStack(spacing: 13) {
            ZStack {
                Circle()
                    .fill(
                        state.isAISearching
                            ? LinearGradient(colors: [.purple.opacity(0.28), .cyan.opacity(0.22)], startPoint: .topLeading, endPoint: .bottomTrailing)
                            : LinearGradient(colors: [.primary.opacity(0.07), .primary.opacity(0.03)], startPoint: .topLeading, endPoint: .bottomTrailing)
                    )
                    .frame(width: 34, height: 34)

                Image(systemName: state.isAISearching ? "sparkles" : "magnifyingglass")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(
                        state.isAISearching
                            ? AnyShapeStyle(LinearGradient(colors: [.purple, .cyan], startPoint: .topLeading, endPoint: .bottomTrailing))
                            : AnyShapeStyle(.secondary)
                    )
                    .symbolEffect(.pulse, isActive: state.isAISearching)
            }

            LauncherSearchField(
                text: $state.query,
                bridge: fieldBridge,
                focusNonce: state.focusNonce,
                placeholder: "앱, 파일명, 수식 또는 \"그때 그 문서 뭐더라…\"",
                onTextChange: { newText in
                    state.onQueryChanged(newText)
                },
                onMoveUp: { state.moveSelection(-1) },
                onMoveDown: { state.moveSelection(1) },
                onSubmit: { cmdHeld in state.activateSelected(revealInFinder: cmdHeld) },
                onTab: { shiftHeld in state.triggerAISearch(bypassCache: shiftHeld) },
                onEscape: {
                    if state.isAISearching {
                        state.cancelAISearch()
                    } else {
                        state.onRequestHideLauncher?()
                    }
                }
            )
            .frame(height: 30)

            if state.isAISearching {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text("분석 중")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.purple.opacity(0.12))
                .clipShape(Capsule())
            } else if !state.isUtilityQuery && !state.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button {
                    state.triggerAISearch(bypassCache: false)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 11, weight: .semibold))
                        Text("AI 찾기")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text("Tab")
                            .font(.system(size: 9.5, weight: .bold, design: .rounded))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.white.opacity(0.14))
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5.5)
                    .background(
                        LinearGradient(
                            colors: [Color(red: 0.45, green: 0.28, blue: 0.88), Color(red: 0.25, green: 0.48, blue: 0.92)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .clipShape(Capsule())
                    .shadow(color: Color.purple.opacity(0.25), radius: 4, y: 1)
                }
                .buttonStyle(.plain)
                .help("Tab: AI 자연어 검색 / ⇧Tab: 캐시 무시 강제 재검색")
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private var filterChipRow: some View {
        let words = ExtensionFilterChip.words(in: state.query)
        return HStack(spacing: 6) {
            ForEach(ExtensionFilterChip.all) { chip in
                let selected = chip.isSelected(in: words)
                Button {
                    toggle(chip)
                } label: {
                    Text(chip.label)
                        .font(.system(size: 11, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? chip.tint : Color.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3.5)
                        .background(selected ? chip.tint.opacity(0.18) : Color.primary.opacity(0.06))
                        .overlay(
                            Capsule().strokeBorder(selected ? chip.tint.opacity(0.45) : Color.clear, lineWidth: 1)
                        )
                        .clipShape(Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .help(chip.tokens.joined(separator: " "))
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 9)
    }

    /// Rewrites the live text of the search field (not just `state.query`) so the cursor and focus stay in the field.
    private func toggle(_ chip: ExtensionFilterChip) {
        let current = fieldBridge.currentText() ?? state.query
        fieldBridge.replaceText(chip.toggled(in: current))
    }

    private var resultsList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 3) {
                    if let err = state.aiErrorText {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text(err)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                            Spacer()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(Color.orange.opacity(0.10))
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .padding(.horizontal, 4)
                        .padding(.bottom, 4)
                    }

                    FolderBrowseHeader()
                    SearchFilterChipsBar(chips: state.activeSearchFilters)

                    if state.isOpeningIndex && !state.isUtilityQuery {
                        ProgressView("검색 색인 준비 중…")
                            .controlSize(.small)
                            .frame(maxWidth: .infinity)
                            .padding()
                    } else if state.rows.isEmpty && !state.isAISearching {
                        emptyPlaceholder
                    } else {
                        ForEach(Array(state.rows.enumerated()), id: \.element.id) { idx, row in
                            if let header = sectionHeader(at: idx) {
                                HStack(spacing: 6) {
                                    Text(header)
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                }
                                .padding(.horizontal, 12)
                                .padding(.top, idx == 0 ? 4 : 10)
                                .padding(.bottom, 2)
                            }

                            LauncherRowView(
                                row: row,
                                liveQuery: state.query.trimmingCharacters(in: .whitespacesAndNewlines),
                                isSelected: idx == state.selectedIndex,
                                appScanner: state.appScanner
                            )
                            .contentShape(Rectangle())
                            .launcherDragOut(path: fileActions.isOpen ? nil : row.filePath)
                            .onTapGesture {
                                guard state.rows.indices.contains(idx), state.rows[idx].id == row.id else { return }
                                state.selectedIndex = idx
                                state.activateSelected(revealInFinder: NSEvent.modifierFlags.contains(.command))
                            }
                        }
                    }
                }
                .padding(.vertical, 8)
                .padding(.horizontal, 10)
            }
            .onChange(of: state.selectedIndex) { _, newIdx in
                if state.rows.indices.contains(newIdx) {
                    withAnimation(.easeOut(duration: 0.08)) {
                        proxy.scrollTo(state.rows[newIdx].id, anchor: .center)
                    }
                }
            }
            .background(FolderBrowseKeyMonitor(state: state, isSuspended: fileActions.isOpen))
        }
    }

    private func sectionHeader(at idx: Int) -> String? {
        guard state.rows.indices.contains(idx) else { return nil }
        let current = sectionCategory(for: state.rows[idx])
        if idx == 0 {
            return current
        }
        let prev = sectionCategory(for: state.rows[idx - 1])
        return current == prev ? nil : current
    }

    private func sectionCategory(for row: LauncherRow) -> String? {
        switch row {
        case .aiTrigger: return nil
        case .command(let command): return command.section
        case .clipboard: return "클립보드 기록"
        case .aiDocument: return "AI 자연어 추천"
        case .bookmark(let bookmark): return BookmarkRowViews.sectionTitle(bookmark)
        case .webSearch: return "웹 검색"
        case .snippet: return "스니펫"
        case .instant(let item):
            switch item {
            case .calculator: return "계산기"
            case .tool(let kind, _, _, _): return kind.section
            case .app: return "애플리케이션"
            case .folder: return "폴더"
            case .document:
                return state.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "최근 문서"
                    : "로컬 문서"
            }
        case .emoji: return "이모지"
        }
    }

    private var emptyPlaceholder: some View {
        VStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(Color.primary.opacity(0.05))
                    .frame(width: 54, height: 54)
                Image(systemName: "text.magnifyingglass")
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            Text(ClipboardSearch.emptyStateText(query: state.query, enabled: state.clipboardHistory.isEnabled) ?? (state.query.isEmpty
                 ? "문서 \(state.stats.ok_documents.groupedString)개 인덱싱됨 · 기억 카드 \(state.stats.memory_card_count.groupedString)개"
                 : state.isUtilityQuery ? (state.aiStatusText ?? "표시할 결과가 없습니다")
                 : "Tab으로 \(state.settingsStore.settings.provider.shortName) 자연어 검색을 실행하세요"))
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
            Text("예: \"작년에 받은 견적서 뭐였지\" · \"ㅋㅋㅇ\" · \"1200 * 12\"")
                .font(.system(size: 11.5))
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, minHeight: 300)
    }

    private var footerBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Circle()
                    .fill(state.isAISearching || state.isScanning ? Color.purple : Color.green.opacity(0.85))
                    .frame(width: 6.5, height: 6.5)

                if let status = state.aiStatusText {
                    Text(status)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text(String(format: "즉시 %.1fms · %@ · 문서 %@개", state.instantElapsedMs, state.settingsStore.settings.provider.shortName, state.stats.ok_documents.groupedString))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary.opacity(0.8))
                        .lineLimit(1)
                }
            }
            keyHint("⌘K", "동작")

            Spacer()

            if state.textPreview != nil {
                HStack(spacing: 9) {
                    keyHint("↩", "열기")
                    keyHint("⌘↩", "폴더")
                    keyHint("↑↓", "다른 문서")
                    keyHint("⌘Y", "닫기")
                    keyHint("⎋", "닫기")
                }
            } else {
                HStack(spacing: 9) {
                    keyHint("↩", "열기")
                    keyHint("⌘↩", "폴더")
                    keyHint("⌘Y", "미리보기")
                    keyHint("⌘L", "크게")
                    if !state.isUtilityQuery { keyHint("Tab", "AI") }
                    keyHint("⇧Tab", "강제")
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(Color.primary.opacity(0.025))
    }

    private func keyHint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 3.5) {
            Text(key)
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .foregroundStyle(.primary.opacity(0.8))
                .padding(.horizontal, 5.5)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: 4.5)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                )
                .clipShape(RoundedRectangle(cornerRadius: 4.5))
            Text(label)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
        }
    }
}

/// A quick-filter chip. Clicking it adds or removes `.ext` words in the query, which the search core interprets as extension filters.
private struct ExtensionFilterChip: Identifiable {
    let label: String
    let extensions: [String]
    let tint: Color

    var id: String { label }
    var tokens: [String] { extensions.map { ".\($0)" } }

    static let all: [ExtensionFilterChip] = [
        ExtensionFilterChip(label: "PDF", extensions: ["pdf"], tint: .red),
        ExtensionFilterChip(label: "HWP", extensions: ["hwp", "hwpx"], tint: .cyan),
        ExtensionFilterChip(label: "Word", extensions: ["docx", "doc"], tint: .blue),
        ExtensionFilterChip(label: "Excel", extensions: ["xlsx", "xls"], tint: .green),
        ExtensionFilterChip(label: "PowerPoint", extensions: ["pptx", "ppt"], tint: .orange),
        ExtensionFilterChip(label: "Markdown", extensions: ["md"], tint: .purple),
        ExtensionFilterChip(label: "Text", extensions: ["txt"], tint: .gray)
    ]

    static func words(in query: String) -> [String] {
        query.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// True when `word` is `.ext` or `ext:ext` (case-insensitive) for the given extension.
    private static func word(_ word: String, matches ext: String) -> Bool {
        let lower = word.lowercased()
        return lower == ".\(ext)" || lower == "ext:\(ext)"
    }

    func isSelected(in words: [String]) -> Bool {
        extensions.allSatisfy { ext in words.contains { Self.word($0, matches: ext) } }
    }

    /// Removes every token of this chip when all are present; otherwise appends the missing ones.
    func toggled(in query: String) -> String {
        let words = Self.words(in: query)
        if isSelected(in: words) {
            return words
                .filter { w in !extensions.contains { Self.word(w, matches: $0) } }
                .joined(separator: " ")
        }
        let missing = extensions
            .filter { ext in !words.contains { Self.word($0, matches: ext) } }
            .map { ".\($0)" }
        let base = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return ([base].filter { !$0.isEmpty } + missing).joined(separator: " ")
    }
}

/// Lets SwiftUI chips edit the AppKit search field in place (keeps first responder and cursor, no IME reset).
@MainActor
private final class SearchFieldBridge: ObservableObject {
    weak var coordinator: LauncherSearchField.Coordinator?

    func currentText() -> String? {
        coordinator?.currentText()
    }

    func replaceText(_ text: String) {
        coordinator?.replaceText(text)
    }
}

/// Custom NSTextField that emits live updates even during Korean 2-Set IME composition.
private final class LiveSearchNSTextField: NSTextField {
    var onLiveTextChange: ((String) -> Void)?

    override func textDidChange(_ notification: Notification) {
        super.textDidChange(notification)
        if let tv = currentEditor() as? NSTextView {
            onLiveTextChange?(tv.string)
        } else {
            onLiveTextChange?(stringValue)
        }
    }
}

/// Native AppKit NSTextField wrapper that handles Korean 2-Set IME composition reliably inside NSPanel.
private struct LauncherSearchField: NSViewRepresentable {
    @Binding var text: String
    let bridge: SearchFieldBridge
    let focusNonce: Int
    let placeholder: String
    let onTextChange: (String) -> Void
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onSubmit: (Bool) -> Void
    let onTab: (Bool) -> Void
    let onEscape: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> LiveSearchNSTextField {
        let tf = LiveSearchNSTextField()
        tf.isBordered = false
        tf.drawsBackground = false
        tf.focusRingType = .none
        tf.font = NSFont.systemFont(ofSize: 20, weight: .regular)
        tf.placeholderString = placeholder
        tf.lineBreakMode = .byTruncatingHead
        tf.usesSingleLineMode = true
        tf.cell?.isScrollable = true
        tf.delegate = context.coordinator
        tf.onLiveTextChange = { [weak coordinator = context.coordinator] s in
            coordinator?.syncLiveString(s)
        }
        context.coordinator.textField = tf
        bridge.coordinator = context.coordinator
        context.coordinator.installMonitors()
        return tf
    }

    func updateNSView(_ nsView: LiveSearchNSTextField, context: Context) {
        context.coordinator.parent = self
        nsView.onLiveTextChange = { [weak coordinator = context.coordinator] s in
            coordinator?.syncLiveString(s)
        }

        // Only reset textField when launcher is explicitly re-opened/cleared (focusNonce changes),
        // NEVER overwrite stringValue mid-typing so Korean IME composition is never interrupted!
        if context.coordinator.lastFocusNonce != focusNonce {
            context.coordinator.lastFocusNonce = focusNonce
            nsView.stringValue = text
            context.coordinator.lastEmitted = text
            DispatchQueue.main.async {
                nsView.window?.makeFirstResponder(nsView)
                if let editor = nsView.currentEditor() as? NSTextView {
                    editor.selectedRange = NSRange(location: editor.string.utf16.count, length: 0)
                }
            }
        }
    }

    static func dismantleNSView(_ nsView: LiveSearchNSTextField, coordinator: Coordinator) {
        coordinator.removeMonitors()
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: LauncherSearchField
        weak var textField: LiveSearchNSTextField?
        var lastFocusNonce: Int = -1
        var lastEmitted: String = ""
        private var keyUpMonitor: Any?
        private var textChangeObserver: NSObjectProtocol?

        init(parent: LauncherSearchField) {
            self.parent = parent
        }

        func installMonitors() {
            if keyUpMonitor == nil {
                keyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyUp]) { [weak self] event in
                    guard let self, NSApp.keyWindow is LauncherPanel else { return event }
                    DispatchQueue.main.async { [weak self] in
                        self?.pollCurrentEditorString()
                    }
                    return event
                }
            }
            if textChangeObserver == nil {
                textChangeObserver = NotificationCenter.default.addObserver(
                    forName: NSText.didChangeNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, NSApp.keyWindow is LauncherPanel else { return }
                        self.pollCurrentEditorString()
                    }
                }
            }
        }

        func removeMonitors() {
            if let keyUpMonitor {
                NSEvent.removeMonitor(keyUpMonitor)
                self.keyUpMonitor = nil
            }
            if let textChangeObserver {
                NotificationCenter.default.removeObserver(textChangeObserver)
                self.textChangeObserver = nil
            }
        }

        func currentText() -> String? {
            guard let tf = textField else { return nil }
            return (tf.currentEditor() as? NSTextView)?.string ?? tf.stringValue
        }

        /// Replaces the field text programmatically, re-focuses the field and parks the cursor at the end.
        func replaceText(_ newText: String) {
            guard let tf = textField else { return }
            if tf.currentEditor() == nil {
                tf.window?.makeFirstResponder(tf)
            }
            if let editor = tf.currentEditor() as? NSTextView {
                if editor.hasMarkedText() { editor.unmarkText() }
                editor.string = newText
                editor.selectedRange = NSRange(location: newText.utf16.count, length: 0)
            } else {
                tf.stringValue = newText
            }
            syncLiveString(newText)
        }

        func pollCurrentEditorString() {
            guard let tf = textField else { return }
            let liveString = (tf.currentEditor() as? NSTextView)?.string ?? tf.stringValue
            syncLiveString(liveString)
        }

        func syncLiveString(_ liveString: String) {
            guard liveString != lastEmitted else { return }
            lastEmitted = liveString
            if parent.text != liveString {
                parent.text = liveString
            }
            parent.onTextChange(liveString)
        }

        func controlTextDidChange(_ obj: Notification) {
            pollCurrentEditorString()
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            syncLiveString(textView.string)

            let flags = NSApp.currentEvent?.modifierFlags.intersection(.deviceIndependentFlagsMask) ?? []

            switch commandSelector {
            case #selector(NSResponder.moveDown(_:)):
                parent.onMoveDown()
                return true
            case #selector(NSResponder.moveUp(_:)):
                parent.onMoveUp()
                return true
            case #selector(NSResponder.insertNewline(_:)):
                if textView.hasMarkedText() {
                    return false
                }
                if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return true }
                parent.onSubmit(flags.contains(.command))
                return true
            case #selector(NSResponder.insertTab(_:)):
                parent.onTab(false)
                return true
            case #selector(NSResponder.insertBacktab(_:)):
                parent.onTab(true)
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onEscape()
                return true
            default:
                return false
            }
        }
    }
}

private struct LauncherRowView: View {
    let row: LauncherRow
    let liveQuery: String
    let isSelected: Bool
    let appScanner: AppBundleScanner

    private var isAIRow: Bool {
        if case .aiDocument = row { return true }
        if case .aiTrigger = row { return true }
        return false
    }

    var body: some View {
        HStack(spacing: 12) {
            rowIcon
            VStack(alignment: .leading, spacing: 2.5) {
                primaryLine
                secondaryLine
            }
            Spacer(minLength: 8)
            DuplicateCopiesBadge(row: row, isSelected: isSelected)
            trailingBadge
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(rowBackground)
        .overlay(alignment: .leading) {
            if isSelected {
                RoundedRectangle(cornerRadius: 2)
                    .fill(
                        isAIRow
                            ? LinearGradient(colors: [.purple, .cyan], startPoint: .top, endPoint: .bottom)
                            : LinearGradient(colors: [.accentColor, .accentColor.opacity(0.7)], startPoint: .top, endPoint: .bottom)
                    )
                    .frame(width: 3, height: 24)
                    .padding(.leading, 3)
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(
                    isSelected
                        ? (isAIRow ? Color.purple.opacity(0.35) : Color.accentColor.opacity(0.28))
                        : (isAIRow ? Color.purple.opacity(0.10) : Color.clear),
                    lineWidth: 1
                )
        )
    }

    @ViewBuilder
    private var rowBackground: some View {
        if isSelected {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(
                    isAIRow
                        ? AnyShapeStyle(LinearGradient(colors: [Color.purple.opacity(0.22), Color.blue.opacity(0.16)], startPoint: .leading, endPoint: .trailing))
                        : AnyShapeStyle(Color.accentColor.opacity(0.18))
                )
        } else if case .aiDocument = row {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color.purple.opacity(0.06))
        } else {
            Color.clear
        }
    }

    @ViewBuilder
    private var rowIcon: some View {
        switch row {
        case .aiTrigger:
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(LinearGradient(colors: [.purple.opacity(0.25), .blue.opacity(0.22)], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 30, height: 30)
                Image(systemName: "sparkles")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(LinearGradient(colors: [.purple, .cyan], startPoint: .topLeading, endPoint: .bottomTrailing))
            }

        case .command(let command):
            LauncherCommandRowViews.icon(command, fileIcon: { appScanner.icon(for: $0) })

        case .clipboard(let entry):
            ClipboardRowViews.icon(entry, appScanner: appScanner)

        case .snippet(let match):
            SnippetRowViews.icon(match)

        case .aiDocument(let doc):
            Image(nsImage: appScanner.icon(for: doc.path))
                .resizable()
                .frame(width: 30, height: 30)

        case .bookmark(let bookmark):
            BookmarkRowViews.icon(bookmark)

        case .instant(let item):
            switch item {
            case .calculator:
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.orange.opacity(0.18))
                        .frame(width: 30, height: 30)
                    Image(systemName: "equal")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.orange)
                }

            case .tool(let kind, _, _, _):
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(kind.tint.opacity(0.18))
                        .frame(width: 30, height: 30)
                    Image(systemName: kind.symbol)
                        .font(.system(size: kind.symbolSize, weight: .semibold))
                        .foregroundStyle(kind.tint)
                }

            case .app(_, _, let path, _, _):
                Image(nsImage: appScanner.icon(for: path))
                    .resizable()
                    .frame(width: 30, height: 30)

            case .folder(let path, _, _, _, _):
                FolderRowIcon(path: path, appScanner: appScanner)

            case .document(_, let path, _, _, _, _, _, _, _):
                Image(nsImage: appScanner.icon(for: path))
                    .resizable()
                    .frame(width: 30, height: 30)
            }

        case .webSearch(let match) where WebSearchRowText.usesSiteStyle:
            WebSearchSiteIcon(match: match)

        case .webSearch:
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.blue.opacity(0.16))
                    .frame(width: 30, height: 30)
                Image(systemName: "globe")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.blue)
            }

        case .emoji(let match):
            EmojiRowViews.icon(match)
        }
    }

    @ViewBuilder
    private var primaryLine: some View {
        switch row {
        case .aiTrigger(let query, let provider):
            let displayQuery = liveQuery.isEmpty ? query : liveQuery
            Text("\(provider)로 내 문서에서 찾기: \"\(displayQuery)\"")
                .font(.system(size: 13.5, weight: .semibold))
                .lineLimit(1)

        case .command(let command):
            LauncherCommandRowViews.title(command)

        case .clipboard(let entry):
            ClipboardRowViews.title(entry)

        case .snippet(let match):
            SnippetRowViews.title(match)

        case .aiDocument(let doc):
            HStack(spacing: 6) {
                Text(doc.filename)
                    .font(.system(size: 13.5, weight: .semibold))
                    .lineLimit(1)
                extBadge(doc.ext)
            }

        case .bookmark(let bookmark):
            BookmarkRowViews.title(bookmark)

        case .instant(let item):
            switch item {
            case .calculator(let expr, let res, _):
                HStack(spacing: 8) {
                    Text(res)
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                    Text("= \(expr)")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

            case .tool(_, let expr, let res, _):
                HStack(spacing: 8) {
                    Text(res)
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(1)
                        .layoutPriority(1)
                    Text(expr)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

            case .app(_, let displayName, _, _, _):
                Text(displayName)
                    .font(.system(size: 13.5, weight: .medium))
                    .lineLimit(1)

            case .folder(_, let name, _, _, _):
                Text(name)
                    .font(.system(size: 13.5, weight: .medium))
                    .lineLimit(1)

            case .document(_, _, let filename, _, let ext, _, _, _, _):
                HStack(spacing: 6) {
                    Text(filename)
                        .font(.system(size: 13.5, weight: .medium))
                        .lineLimit(1)
                    extBadge(ext)
                }
            }

        case .webSearch(let match):
            Text("\(match.name)에서 ‘\(match.text)’ 검색")
                .font(.system(size: 13.5, weight: .semibold))
                .lineLimit(1)

        case .emoji(let match):
            EmojiRowViews.title(match)
        }
    }

    @ViewBuilder
    private var secondaryLine: some View {
        switch row {
        case .aiTrigger:
            Text("로컬 카탈로그·목차·기억 카드를 분석해 가장 정확한 문서를 최상단에 찾아줍니다")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)

        case .command(let command):
            LauncherCommandDetailLine(command: command, isSelected: isSelected)

        case .clipboard(let entry):
            ClipboardRowViews.detail(entry)

        case .snippet(let match):
            SnippetRowViews.detail(match)

        case .aiDocument(let doc):
            VStack(alignment: .leading, spacing: 2) {
                Text(doc.reason)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.88))
                    .lineLimit(1)
                HStack(spacing: 4) {
                    Image(systemName: "folder")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                    Text(breadcrumb(doc.folderPath))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

        case .bookmark(let bookmark):
            BookmarkRowViews.detail(bookmark)

        case .instant(let item):
            switch item {
            case .calculator:
                Text("Enter를 눌러 계산 결과 복사")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

            case .tool(let kind, _, _, _):
                Text(kind.hint)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

            case .folder(_, _, let parentPath, let docCount, _):
                HStack(spacing: 5) {
                    Image(systemName: "folder")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                    Text(breadcrumb(parentPath))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if docCount >= 0 { // browsed folders (docCount -1) have no indexed-document count
                        Text("· \(FolderRowText.docCountLabel(docCount))")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }

            case .app(_, _, let path, _, _):
                Text(path)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

            case .document(_, _, _, let folderPath, _, _, let summary, let snippet, _):
                HStack(spacing: 5) {
                    if LockedFileDetector.isLockedPreview(snippet) {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.orange)
                        Text("암호 걸린 파일 · 파일명으로만 검색")
                            .font(.system(size: 11))
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                            .fixedSize()
                    }
                    Image(systemName: "folder")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                    Text(breadcrumb(folderPath))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if let summary, !summary.isEmpty {
                        Text("· \(summary)")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
            }

        case .webSearch(let match) where WebSearchRowText.usesSiteStyle:
            Text(WebSearchRowText.detail(match))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)

        case .webSearch(let match):
            Text("Enter를 눌러 브라우저에서 열기 · \(match.url.host ?? "")")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)

        case .emoji(let match):
            EmojiRowViews.detail(match)
        }
    }

    @ViewBuilder
    private var trailingBadge: some View {
        switch row {
        case .aiTrigger:
            Text("Tab / ↩")
                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                .foregroundStyle(.purple)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.purple.opacity(0.14))
                .clipShape(Capsule())

        case .command(let command):
            LauncherCommandRowViews.badge(command)

        case .clipboard:
            ClipboardRowViews.badge(pasteOnEnter: ClipboardMonitor.pasteOnEnterForBadge)

        case .snippet(let match):
            SnippetRowViews.badge(match)

        case .aiDocument(let doc):
            HStack(spacing: 4) {
                Image(systemName: doc.fromCache ? "bolt.fill" : "sparkles")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(doc.fromCache ? .green : .purple)
                Text("AI \(Int(min(1.0, max(0.0, doc.confidence)) * 100))%")
                    .font(.system(size: 10.5, weight: .bold, design: .rounded))
                    .foregroundStyle(doc.fromCache ? .green : .purple)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background((doc.fromCache ? Color.green : Color.purple).opacity(0.14))
            .clipShape(Capsule())
            .help(doc.fromCache ? "로컬 캐시 히트 (0토큰)" : "AI 의미 매칭 신뢰도")

        case .bookmark(let bookmark):
            BookmarkRowViews.badge(bookmark)

        case .instant(.app):
            Text("앱")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.06))
                .clipShape(Capsule())

        case .instant(.folder):
            Text("폴더")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.blue)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.blue.opacity(0.12))
                .clipShape(Capsule())

        case .instant(.tool(let kind, _, _, _)):
            Text(kind.badge)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(kind.tint)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(kind.tint.opacity(0.12))
                .clipShape(Capsule())

        case .instant(.calculator):
            Text("계산")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.orange)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.orange.opacity(0.12))
                .clipShape(Capsule())

        case .instant(.document):
            EmptyView()

        case .webSearch(let match) where WebSearchRowText.usesSiteStyle:
            Text(WebSearchRowText.badge(match, isSelected: isSelected))
                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                .foregroundStyle(.blue)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.blue.opacity(0.12))
                .clipShape(Capsule())

        case .webSearch:
            Text("웹 ↩")
                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                .foregroundStyle(.blue)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.blue.opacity(0.12))
                .clipShape(Capsule())

        case .emoji:
            EmojiRowViews.badge()
        }
    }

    private func extBadge(_ ext: String) -> some View {
        let lower = ext.lowercased()
        let tint: Color = switch lower {
        case "hwp", "hwpx": .cyan
        case "pdf": .red
        case "xlsx", "xls", "csv": .green
        case "docx", "doc": .blue
        case "pptx", "ppt": .orange
        default: .secondary
        }
        return Text(lower.uppercased())
            .font(.system(size: 9, weight: .bold, design: .rounded))
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1.5)
            .background(tint.opacity(0.15))
            .foregroundStyle(tint)
            .clipShape(Capsule())
    }

    private func breadcrumb(_ folderPath: String) -> String {
        folderPath.replacingOccurrences(of: "/", with: " › ")
    }
}

/// Captures Cmd+Y (Quick Look) and Cmd+C (Copy selected path) cleanly when launcher panel is key.
private struct ShortcutMonitorView: NSViewRepresentable {
    let state: AppState

    func makeCoordinator() -> Coordinator {
        Coordinator(state: state)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.install()
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.isEnabled = context.environment.isEnabled
        context.coordinator.state = state
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.remove()
    }

    @MainActor
    final class Coordinator {
        var state: AppState
        var isEnabled = true
        private var monitor: Any?

        init(state: AppState) {
            self.state = state
        }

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
            guard isEnabled, NSApp.keyWindow is LauncherPanel else { return event }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let isReturn = event.keyCode == 36 || event.keyCode == 76
            if isReturn && event.isARepeat { return nil }
            // AppKit can interpret Option-Return as insertNewlineIgnoringFieldEditor.
            if isReturn, flags.intersection([.command, .shift, .option, .control]) == .option,
               state.rows.indices.contains(state.selectedIndex),
               case .command(let command) = state.rows[state.selectedIndex], command.alternate != nil,
               let editor = NSApp.keyWindow?.firstResponder as? NSTextView, !editor.hasMarkedText(),
               editor.string == state.query {
                state.runLauncherCommand(command, alternate: true, event: event)
                return nil
            }

            if state.textPreview != nil {
                let responder = NSApp.keyWindow?.firstResponder as? NSTextView
                let inSearchField = responder?.isFieldEditor ?? false
                switch event.keyCode {
                case 53: // Esc -> back to the results list (instead of hiding the launcher)
                    if inSearchField, responder?.hasMarkedText() == true { return event }
                    state.closeTextPreview()
                    return nil
                case 36, 76: // Return while the preview text has focus -> open / reveal like the list
                    if !inSearchField {
                        state.activateSelected(revealInFinder: flags.contains(.command))
                        return nil
                    }
                default:
                    break
                }
            }

            // ⌘1…⌘9 -> open the Nth fallback web search (Alfred-style); passes through when there is none
            if !event.isARepeat, (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true,
               let number = WebSearchFallback.shortcutNumber(keyCode: event.keyCode, flags: flags),
               state.openWebFallback(number: number) {
                return nil
            }
            if flags.contains(.command) {
                switch event.keyCode {
                case 16: // Cmd+Y -> Quick Look / text preview; Shift+Cmd+Y -> text preview for any indexed doc
                    state.quickLookSelected(forceText: flags.contains(.shift))
                    return nil
                case 37 where !flags.contains(.option) && !flags.contains(.control):
                    // Cmd+L -> 크게 보기 (selection / selected row / query); Shift+Cmd+L -> the whole query
                    if (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true { return event }
                    let editor = NSApp.keyWindow?.firstResponder as? NSTextView
                    let selection = editor.flatMap { $0.selectedRange.length > 0 ? ($0.string as NSString).substring(with: $0.selectedRange) : nil }
                    state.showLargeType(selection: selection, queryOnly: flags.contains(.shift))
                    return nil
                case 8: // Cmd+C -> Copy path when no text selected in search field
                    if let editor = NSApp.keyWindow?.firstResponder as? NSTextView,
                       editor.selectedRange.length > 0 {
                        return event
                    }
                    if state.rows.indices.contains(state.selectedIndex),
                       state.rows[state.selectedIndex].filePath != nil {
                        state.copySelectedPath()
                        return nil
                    }
                    if state.copySelectedBookmarkURL() { return nil }
                default:
                    break
                }
            }
            // ⌥↩ on a row with identical copies -> pick which location to open
            if flags == [.option], event.keyCode == 36 || event.keyCode == 76,
               state.showDuplicateCopiesMenu() {
                return nil
            }
            return event
        }
    }
}
