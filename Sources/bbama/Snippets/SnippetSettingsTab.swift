import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class SnippetSettingsUIState: ObservableObject {
    // Add form
    @Published var draftKeyword: String = ""
    @Published var draftText: String = ""
    @Published var draftHint: String = SnippetSettingsTab.defaultTextHint
    // List
    @Published var search: String = ""
    @Published var editingID: UUID? = nil
    @Published var editKeyword: String = ""
    @Published var editName: String = ""
    @Published var editText: String = ""
    @Published var pendingDeleteID: UUID? = nil
    // Advanced
    @Published var advancedExpanded: Bool = false
    @Published var newBundleID: String = ""
    @Published var message: String? = nil
    @Published var accessibilityTrusted: Bool = SnippetCenter.isAccessibilityTrusted

    func startEditing(_ s: Snippet) {
        editingID = s.id
        editKeyword = s.keyword
        editName = s.name
        editText = s.text
    }
}

/// Settings → 스니펫: a one-step add form, the list (edited in place), and the rarely needed options under 「고급」.
struct SnippetSettingsTab: View {
    @Binding var settings: SnippetSettings
    @ObservedObject var center: SnippetCenter
    @StateObject private var ui: SnippetSettingsUIState
    @FocusState private var focus: Field?

    private enum Field: Hashable { case keyword, text, editKeyword, editText }

    static let defaultTextHint = "붙여넣을 내용 (여러 줄 가능)"
    /// Above this many snippets a search field appears over the list.
    static let searchThreshold = 8

    init(settings: Binding<SnippetSettings>, center: SnippetCenter, ui: SnippetSettingsUIState? = nil) {
        _settings = settings
        self.center = center
        _ui = StateObject(wrappedValue: ui ?? SnippetSettingsUIState())
    }

    var body: some View {
        Form {
            addSection
            listSection
            Section {
                DisclosureGroup("고급", isExpanded: $ui.advancedExpanded) {
                    advancedContent
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            center.loadIfNeeded()
            ui.accessibilityTrusted = SnippetCenter.isAccessibilityTrusted
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            ui.accessibilityTrusted = SnippetCenter.isAccessibilityTrusted
        }
        .confirmationDialog(
            "이 스니펫을 지울까요?",
            isPresented: Binding(get: { ui.pendingDeleteID != nil }, set: { if !$0 { ui.pendingDeleteID = nil } })
        ) {
            Button("삭제", role: .destructive) {
                if let id = ui.pendingDeleteID {
                    center.delete(id: id)
                    if ui.editingID == id { ui.editingID = nil }
                }
                ui.pendingDeleteID = nil
            }
            Button("취소", role: .cancel) { ui.pendingDeleteID = nil }
        }
    }

    // MARK: - Add

    private var draftProblem: SnippetDraft.Problem? {
        SnippetDraft.problem(keyword: ui.draftKeyword, text: ui.draftText, existing: center.snippets)
    }

    /// Only problems worth shouting about while typing (empty fields just keep 추가 greyed out).
    private var draftWarning: String? {
        switch draftProblem {
        case .duplicate, .whitespace: return draftProblem?.message
        default: return nil
        }
    }

    private var addSection: some View {
        Section {
            Text("자주 쓰는 문구를 저장해 두고, 런처에서 `;키워드`를 치고 ↩ 하면 바로 붙여넣어요.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("키워드").frame(width: 40, alignment: .leading)
                TextField("", text: $ui.draftKeyword, prompt: Text("예: 계좌"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .frame(width: 140)
                    .focused($focus, equals: .keyword)
                    .onSubmit { focus = .text }
                keywordLine
                Spacer(minLength: 0)
            }
            HStack(alignment: .top, spacing: 8) {
                Text("내용").frame(width: 40, alignment: .leading).padding(.top, 4)
                textBox($ui.draftText, hint: ui.draftHint, field: .text, height: 54)
            }
            HStack(spacing: 8) {
                if let warning = draftWarning {
                    Label(warning, systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Spacer()
                Button("추가") { addDraft() }
                    .buttonStyle(.borderedProminent)
                    .disabled(draftProblem != nil)
            }
            HStack(spacing: 6) {
                Text("빠르게 시작")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(SnippetStarter.all, id: \.title) { starter in
                    Button(starter.title) { fill(starter) }
                        .controlSize(.small)
                }
            }
        } header: {
            Text("새 스니펫")
        }
    }

    @ViewBuilder
    private var keywordLine: some View {
        if draftWarning == nil, let hint = SnippetDraft.keywordHint(ui.draftKeyword, autoExpand: settings.autoExpand) {
            Text(hint)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private func textBox(_ text: Binding<String>, hint: String, field: Field, height: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: text)
                .font(.system(size: 12))
                .scrollContentBackground(.hidden)
                .focused($focus, equals: field)
            if text.wrappedValue.isEmpty {
                Text(hint)
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
                    .padding(.leading, 5)
                    .allowsHitTesting(false)
            }
        }
        .padding(4)
        .frame(height: height)
        .background(Color(nsColor: .textBackgroundColor))
        .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.secondary.opacity(0.35)))
        .clipShape(RoundedRectangle(cornerRadius: 5))
    }

    private func fill(_ starter: SnippetStarter) {
        ui.draftKeyword = starter.freeKeyword(existing: center.snippets)
        ui.draftText = starter.text
        ui.draftHint = starter.hint
        ui.message = nil
        focus = .text
    }

    private func addDraft() {
        guard let added = center.addDraft(keyword: ui.draftKeyword, text: ui.draftText) else { return }
        ui.draftKeyword = ""
        ui.draftText = ""
        ui.draftHint = Self.defaultTextHint
        ui.message = "\(added.keyword) 추가했어요 · 런처에서 \(added.keyword) ↩"
        focus = .keyword
    }

    // MARK: - List

    private var visibleSnippets: [Snippet] {
        let q = ui.search.trimmingCharacters(in: .whitespaces)
        guard center.snippets.count > Self.searchThreshold, !q.isEmpty else { return center.snippets }
        let hits = Set(SnippetSearch.rank(center.snippets, text: q, limit: center.snippets.count).map(\.id))
        return center.snippets.filter { hits.contains($0.id) }
    }

    private var listSection: some View {
        Section {
            if center.snippets.count > Self.searchThreshold {
                TextField("", text: $ui.search, prompt: Text("키워드나 내용으로 찾기"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
            }
            if center.snippets.isEmpty {
                Text("아직 없어요. 위에서 추가하거나, 아래 「Mac 텍스트 대치 가져오기」로 이미 쓰던 걸 불러오세요.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(visibleSnippets) { s in
                if ui.editingID == s.id {
                    inlineEditor(s)
                } else {
                    listRow(s)
                }
            }
            HStack {
                Button("Mac 텍스트 대치 가져오기") { importTextReplacements() }
                    .help("시스템 설정 → 키보드 → 텍스트 대치에 저장해 둔 항목을 스니펫으로 가져옵니다 (키워드 앞에 ; 를 붙임)")
                Spacer()
                if let message = ui.message ?? center.lastSaveError.map({ "저장 실패: \($0)" }) {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .controlSize(.small)
        } header: {
            Text("내 스니펫 \(center.snippets.count)개")
        }
    }

    private func listRow(_ s: Snippet) -> some View {
        HStack(spacing: 10) {
            Text(s.keyword.isEmpty ? "(키워드 없음)" : s.keyword)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(s.keyword.isEmpty ? .secondary : .primary)
                .frame(width: 110, alignment: .leading)
                .lineLimit(1)
                .truncationMode(.tail)
            Text(s.name.isEmpty ? SnippetSearch.preview(s.text, maxLength: 60) : "\(s.name) · \(SnippetSearch.preview(s.text, maxLength: 40))")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                ui.startEditing(s)
                focus = .editText
            } label: {
                Image(systemName: "pencil")
            }
            .buttonStyle(.borderless)
            .help("고치기")
            Button {
                ui.pendingDeleteID = s.id
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("지우기")
        }
    }

    private func inlineEditor(_ s: Snippet) -> some View {
        let problem = SnippetDraft.problem(keyword: ui.editKeyword, text: ui.editText,
                                           existing: center.snippets, ignoring: s.id)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("키워드").frame(width: 40, alignment: .leading)
                TextField("", text: $ui.editKeyword, prompt: Text("예: 계좌"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .frame(width: 140)
                    .focused($focus, equals: .editKeyword)
                    .onSubmit { focus = .editText }
                TextField("", text: $ui.editName, prompt: Text("이름 (선택)"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
            }
            HStack(alignment: .top, spacing: 8) {
                Text("내용").frame(width: 40, alignment: .leading).padding(.top, 4)
                textBox($ui.editText, hint: Self.defaultTextHint, field: .editText, height: 70)
            }
            Text("내용에 넣을 수 있는 값: `{date}` 오늘 날짜 · `{date+7}` 7일 뒤 · `{time}` 지금 시각 · `{weekday}` 요일 · `{clipboard}` 지금 클립보드 · `{cursor}` 붙여넣은 뒤 커서 자리")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                if let problem {
                    Label(problem.message, systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Spacer()
                Button {
                    center.move(id: s.id, by: -1)
                } label: { Image(systemName: "arrow.up") }
                    .help("위로")
                Button {
                    center.move(id: s.id, by: 1)
                } label: { Image(systemName: "arrow.down") }
                    .help("아래로")
                Button("취소") { ui.editingID = nil }
                Button("저장") { saveEdit(s) }
                    .buttonStyle(.borderedProminent)
                    .disabled(problem != nil)
            }
            .controlSize(.small)
        }
        .padding(.vertical, 4)
    }

    private func saveEdit(_ original: Snippet) {
        guard SnippetDraft.problem(keyword: ui.editKeyword, text: ui.editText,
                                   existing: center.snippets, ignoring: original.id) == nil else { return }
        var s = original
        // A keyword saved without `;` long ago stays as it is unless the user changes it.
        s.keyword = ui.editKeyword == original.keyword ? original.keyword : SnippetKeyword.normalize(ui.editKeyword)
        s.name = ui.editName.trimmingCharacters(in: .whitespacesAndNewlines)
        s.text = ui.editText
        center.update(s)
        ui.editingID = nil
    }

    private func importTextReplacements() {
        let pairs = TextReplacementReader.readAll()
        guard !pairs.isEmpty else {
            ui.message = "가져올 텍스트 대치가 없어요"
            return
        }
        let result = center.importTextReplacements(pairs)
        ui.message = "\(result.added)개 가져왔어요" + (result.skipped > 0 ? " · 이미 있거나 겹쳐서 \(result.skipped)개 건너뜀" : "")
    }

    // MARK: - Advanced

    private var advancedContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("어디서나 자동으로 바꾸기 (키워드를 치면 내용으로)", isOn: $settings.autoExpand)
            Text("자동 바꾸기는 영문 키워드만(예: ;acc). 한글 키워드는 런처에서 ;계좌 로 써요.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Picker("바꾸는 때", selection: $settings.trigger) {
                Text("키워드를 다 치는 순간").tag(SnippetSettings.Trigger.immediate)
                Text("키워드 뒤에 스페이스").tag(SnippetSettings.Trigger.space)
            }
            .disabled(!settings.autoExpand)
            Toggle("붙여넣은 뒤 원래 클립보드 되돌리기", isOn: $settings.restoreClipboard)
            accessibilityRow

            Divider()
            Text("자동으로 바꾸지 않을 앱 (비밀번호 칸에서는 늘 꺼져요)")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                TextField("", text: $ui.newBundleID, prompt: Text("번들 ID (예: com.apple.Terminal)"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                Button("추가") {
                    addBundleID(ui.newBundleID)
                    ui.newBundleID = ""
                }
                .disabled(ui.newBundleID.trimmingCharacters(in: .whitespaces).isEmpty)
                Button("앱 선택…") { chooseApp() }
            }
            .controlSize(.small)
            ForEach(settings.excludedBundleIDs, id: \.self) { id in
                HStack {
                    Text(Self.appName(for: id).map { "\($0) (\(id))" } ?? id)
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button(role: .destructive) {
                        settings.excludedBundleIDs.removeAll { $0 == id }
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                }
            }
            Button("기본 목록으로 되돌리기") {
                settings.excludedBundleIDs = SnippetSettings.defaultExcludedBundleIDs
            }
            .controlSize(.small)
            .disabled(settings.excludedBundleIDs == SnippetSettings.defaultExcludedBundleIDs)

            Divider()
            HStack {
                Text("파일로 옮기기")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("가져오기…") { importFile() }
                Button("내보내기…") { exportFile() }
                    .disabled(center.snippets.isEmpty)
            }
            .controlSize(.small)
        }
        .padding(.top, 6)
    }

    private var accessibilityRow: some View {
        HStack {
            Image(systemName: ui.accessibilityTrusted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(ui.accessibilityTrusted ? .green : .orange)
            Text(ui.accessibilityTrusted
                 ? "손쉬운 사용 권한이 있어 자동 바꾸기와 바로 붙여넣기를 쓸 수 있어요."
                 : "자동 바꾸기와 바로 붙여넣기는 손쉬운 사용 권한이 필요해요. 없으면 런처에서 복사만 해요.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            if !ui.accessibilityTrusted {
                Button("권한 허용…") {
                    SnippetCenter.requestAccessibility()
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .controlSize(.small)
            }
        }
    }

    private func importFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.prompt = "가져오기"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let data = try? Data(contentsOf: url), let result = center.importLibrary(from: data) else {
            ui.message = "스니펫 파일을 읽지 못했어요 (JSON 형식 확인)"
            return
        }
        ui.message = "\(result.added)개 가져왔어요" + (result.skipped > 0 ? " · 같은 키워드 \(result.skipped)개는 건너뜀" : "")
    }

    private func exportFile() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "bbama-snippets.json"
        guard panel.runModal() == .OK, let url = panel.url, let data = center.exportData() else { return }
        do {
            try data.write(to: url, options: [.atomic])
            ui.message = "\(center.snippets.count)개를 내보냈어요"
        } catch {
            ui.message = "내보내기 실패: \(error.localizedDescription)"
        }
    }

    private func addBundleID(_ raw: String) {
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, !id.contains(" ") else { return }
        guard !settings.excludedBundleIDs.contains(where: { $0.caseInsensitiveCompare(id) == .orderedSame }) else { return }
        settings.excludedBundleIDs.append(id)
    }

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "제외"
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            if let id = Bundle(url: url)?.bundleIdentifier { addBundleID(id) }
        }
    }

    private static func appName(for bundleID: String) -> String? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }
}
