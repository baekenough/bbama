import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class SnippetSettingsUIState: ObservableObject {
    @Published var selectedID: UUID? = nil
    @Published var newBundleID: String = ""
    @Published var message: String? = nil
    @Published var confirmDelete: Bool = false
    @Published var accessibilityTrusted: Bool = SnippetCenter.isAccessibilityTrusted
}

/// Settings → 스니펫: turn snippets on, auto-expansion, the snippet list and its editor, excluded apps.
struct SnippetSettingsTab: View {
    @ObservedObject var settingsStore: SettingsStore
    @ObservedObject var center: SnippetCenter
    @StateObject private var ui = SnippetSettingsUIState()

    private var opts: Binding<SnippetSettings> { $settingsStore.settings.snippets }

    /// Shown (greyed, not saved) while the list is empty.
    static let examples: [(String, String)] = [
        (";acc", "계좌번호 (예: 은행 000-000000-00000 예금주)"),
        (";addr", "회사 주소"),
        (";today", "{date} → 오늘 날짜"),
        (";sig", "메일 서명 (여러 줄)"),
    ]

    var body: some View {
        Form {
            Section("스니펫") {
                Toggle("스니펫 사용", isOn: opts.enabled)
                Text("자주 쓰는 문구(계좌번호, 주소, 안내 문구)를 저장해 두고 바로 넣습니다. 런처에서 `;`로 시작해 입력하면(`;계좌`, `;` 만 치면 전체) 스니펫이 나오고 ↩로 이전 앱에 붙여넣습니다. `sn` 또는 `스니펫`으로도 찾을 수 있습니다. 내용은 이 Mac에만 저장됩니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("어디서나 자동으로 바꾸기") {
                Toggle("키워드를 치면 바로 내용으로 바꾸기", isOn: opts.autoExpand)
                    .disabled(!settingsStore.settings.snippets.enabled)
                Picker("바꾸는 시점", selection: opts.trigger) {
                    Text("키워드를 다 치는 순간").tag(SnippetSettings.Trigger.immediate)
                    Text("키워드 뒤에 스페이스").tag(SnippetSettings.Trigger.space)
                }
                .disabled(!settingsStore.settings.snippets.enabled || !settingsStore.settings.snippets.autoExpand)
                Toggle("붙여넣은 뒤 원래 클립보드 되돌리기", isOn: opts.restoreClipboard)
                Text("영문 입력 상태에서 `;acc`처럼 영문·기호로 된 키워드만 자동으로 바뀝니다(한글 키워드는 런처에서 사용). 비밀번호 칸처럼 입력이 보호될 때와 아래 제외 앱에서는 동작하지 않고, 친 글자는 저장하거나 기록하지 않습니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                accessibilityRow
            }

            Section("스니펫 목록 (\(center.snippets.count)개)") {
                if center.snippets.isEmpty {
                    ForEach(Self.examples, id: \.0) { ex in
                        HStack {
                            Text(ex.0).font(.system(.caption, design: .monospaced))
                            Text(ex.1).font(.caption)
                        }
                        .foregroundStyle(.tertiary)
                    }
                }
                ForEach(center.snippets) { s in
                    snippetListRow(s)
                }
                HStack {
                    Button("추가") {
                        let s = center.add(Snippet(keyword: "", name: "", text: ""))
                        ui.selectedID = s.id
                    }
                    Spacer()
                    Button("가져오기…") { importFile() }
                    Button("내보내기…") { exportFile() }
                        .disabled(center.snippets.isEmpty)
                }
                .controlSize(.small)
                if let message = ui.message ?? center.lastSaveError.map({ "저장 실패: \($0)" }) {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
            }

            if let id = ui.selectedID, center.snippets.contains(where: { $0.id == id }) {
                editor(for: id)
            }

            Section("자동으로 바꾸지 않을 앱") {
                HStack {
                    TextField("번들 ID (예: com.apple.Terminal)", text: $ui.newBundleID)
                    Button("추가") {
                        addBundleID(ui.newBundleID)
                        ui.newBundleID = ""
                    }
                    .disabled(ui.newBundleID.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button("앱 선택…") { chooseApp() }
                }
                ForEach(settingsStore.settings.snippets.excludedBundleIDs, id: \.self) { id in
                    HStack {
                        Text(Self.appName(for: id).map { "\($0) (\(id))" } ?? id)
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button(role: .destructive) {
                            settingsStore.settings.snippets.excludedBundleIDs.removeAll { $0 == id }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                    }
                }
                Button("기본 목록으로 되돌리기") {
                    settingsStore.settings.snippets.excludedBundleIDs = SnippetSettings.defaultExcludedBundleIDs
                }
                .controlSize(.small)
                .disabled(settingsStore.settings.snippets.excludedBundleIDs == SnippetSettings.defaultExcludedBundleIDs)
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
    }

    private var accessibilityRow: some View {
        HStack {
            Image(systemName: ui.accessibilityTrusted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(ui.accessibilityTrusted ? .green : .orange)
            Text(ui.accessibilityTrusted
                 ? "손쉬운 사용 권한이 있어 자동 바꾸기와 바로 붙여넣기를 쓸 수 있습니다."
                 : "자동 바꾸기와 바로 붙여넣기는 손쉬운 사용 권한이 필요합니다. 권한이 없으면 런처에서 복사만 합니다.")
                .font(.caption)
                .foregroundStyle(.secondary)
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

    private func snippetListRow(_ s: Snippet) -> some View {
        let issues = SnippetValidation.issues(for: s, in: center.snippets, trigger: settingsStore.settings.snippets.trigger)
        let hasError = issues.contains { $0.level == .error }
        return HStack(spacing: 8) {
            Text(s.keyword.isEmpty ? "(키워드 없음)" : s.keyword)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(s.keyword.isEmpty ? .secondary : .primary)
                .frame(width: 90, alignment: .leading)
                .lineLimit(1)
            Text(s.name.isEmpty ? SnippetSearch.preview(s.text, maxLength: 40) : s.name)
                .font(.caption)
                .lineLimit(1)
                .foregroundStyle(.secondary)
            Spacer()
            if hasError {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
            }
            Button(ui.selectedID == s.id ? "닫기" : "편집") {
                ui.selectedID = ui.selectedID == s.id ? nil : s.id
            }
            .buttonStyle(.borderless)
        }
    }

    @ViewBuilder
    private func editor(for id: UUID) -> some View {
        let current = center.snippets.first { $0.id == id } ?? Snippet()
        Section("편집: \(current.displayName.isEmpty ? "새 스니펫" : current.displayName)") {
            TextField("키워드 (예: ;acc)", text: binding(id, \.keyword))
            TextField("이름 (선택)", text: binding(id, \.name))
            VStack(alignment: .leading, spacing: 4) {
                Text("내용").font(.caption).foregroundStyle(.secondary)
                TextEditor(text: binding(id, \.text))
                    .font(.system(size: 12))
                    .frame(minHeight: 80, maxHeight: 140)
            }
            Text("넣을 수 있는 값: `{date}` 오늘 날짜 · `{date:yyyy년 M월 d일}` 형식 지정 · `{date+7}` 7일 뒤 · `{time}` · `{weekday}` 요일 · `{clipboard}` 지금 클립보드 · `{cursor}` 붙여넣은 뒤 커서 위치")
                .font(.caption2)
                .foregroundStyle(.secondary)
            ForEach(Array(SnippetValidation.issues(for: current, in: center.snippets,
                                                   trigger: settingsStore.settings.snippets.trigger).enumerated()),
                    id: \.offset) { _, issue in
                Label(issue.message, systemImage: issue.level == .error ? "exclamationmark.circle" : "info.circle")
                    .font(.caption)
                    .foregroundStyle(issue.level == .error ? .orange : .secondary)
            }
            HStack {
                Button("위로") { center.move(id: id, by: -1) }
                Button("아래로") { center.move(id: id, by: 1) }
                Spacer()
                Button("삭제", role: .destructive) { ui.confirmDelete = true }
            }
            .controlSize(.small)
            .confirmationDialog("이 스니펫을 지울까요?", isPresented: $ui.confirmDelete) {
                Button("삭제", role: .destructive) {
                    center.delete(id: id)
                    ui.selectedID = nil
                }
                Button("취소", role: .cancel) {}
            }
        }
    }

    private func binding(_ id: UUID, _ keyPath: WritableKeyPath<Snippet, String>) -> Binding<String> {
        Binding(
            get: { center.snippets.first { $0.id == id }?[keyPath: keyPath] ?? "" },
            set: { value in
                guard var s = center.snippets.first(where: { $0.id == id }) else { return }
                s[keyPath: keyPath] = value
                center.update(s)
            }
        )
    }

    private func importFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.prompt = "가져오기"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let data = try? Data(contentsOf: url), let result = center.importLibrary(from: data) else {
            ui.message = "스니펫 파일을 읽지 못했습니다 (JSON 형식 확인)"
            return
        }
        ui.message = "\(result.added)개 가져옴" + (result.skipped > 0 ? " · 같은 키워드 \(result.skipped)개는 건너뜀" : "")
    }

    private func exportFile() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "bbama-snippets.json"
        guard panel.runModal() == .OK, let url = panel.url, let data = center.exportData() else { return }
        do {
            try data.write(to: url, options: [.atomic])
            ui.message = "\(center.snippets.count)개를 내보냈습니다"
        } catch {
            ui.message = "내보내기 실패: \(error.localizedDescription)"
        }
    }

    private func addBundleID(_ raw: String) {
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, !id.contains(" ") else { return }
        var list = settingsStore.settings.snippets.excludedBundleIDs
        guard !list.contains(where: { $0.caseInsensitiveCompare(id) == .orderedSame }) else { return }
        list.append(id)
        settingsStore.settings.snippets.excludedBundleIDs = list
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
