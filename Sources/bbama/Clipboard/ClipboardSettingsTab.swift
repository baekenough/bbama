import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class ClipboardSettingsUIState: ObservableObject {
    @Published var newBundleID: String = ""
    @Published var confirmClear: Bool = false
    @Published var accessibilityTrusted: Bool = ClipboardMonitor.isAccessibilityTrusted
}

/// Settings → 클립보드: turn the history on, retention, paste behaviour, excluded apps, clear.
struct ClipboardSettingsTab: View {
    @ObservedObject var settingsStore: SettingsStore
    @ObservedObject var monitor: ClipboardMonitor
    @StateObject private var ui = ClipboardSettingsUIState()

    private var clip: Binding<ClipboardHistorySettings> { $settingsStore.settings.clipboardHistory }

    var body: some View {
        Form {
            Section("클립보드 기록") {
                Toggle("복사한 내용 기록하기", isOn: clip.enabled)
                Text("복사한 텍스트와 파일 경로를 이 Mac에만 저장합니다(어디로도 보내지 않음). 런처에서 `cb` 또는 `클립`을 입력하면 기록이 나오고, `cb 계좌`처럼 뒤에 단어를 붙이면 그 단어가 들어간 항목만 보입니다. 끄면 새로 기록하지 않으며, 이미 저장된 기록은 「기록 지우기」로 지울 수 있습니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Picker("최대 개수", selection: clip.maxItems) {
                    ForEach(ClipboardHistorySettings.maxItemsChoices, id: \.self) { n in
                        Text("\(n.groupedString)개").tag(n)
                    }
                }
                Picker("보관 기간", selection: clip.maxAgeDays) {
                    ForEach(ClipboardHistorySettings.maxAgeChoices, id: \.self) { d in
                        Text(d == 1 ? "1일" : "\(d)일").tag(d)
                    }
                }
                Toggle("Finder에서 복사한 파일도 기록 (경로만 저장)", isOn: clip.recordFiles)

                HStack {
                    Text("저장된 기록 \(monitor.entryCount.groupedString)개")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("기록 지우기", role: .destructive) {
                        ui.confirmClear = true
                    }
                    .disabled(monitor.entryCount == 0)
                }
                .confirmationDialog("클립보드 기록을 모두 지울까요?", isPresented: $ui.confirmClear) {
                    Button("모두 지우기", role: .destructive) { monitor.clear() }
                    Button("취소", role: .cancel) {}
                }
            }

            Section("붙여넣기") {
                Toggle("↩로 이전 앱에 바로 붙여넣기 (⌘↩는 복사만)", isOn: clip.pasteOnEnter)
                HStack {
                    Image(systemName: ui.accessibilityTrusted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(ui.accessibilityTrusted ? .green : .orange)
                    Text(ui.accessibilityTrusted
                         ? "손쉬운 사용 권한이 있어 바로 붙여넣을 수 있습니다."
                         : "바로 붙여넣으려면 손쉬운 사용 권한이 필요합니다. 권한이 없으면 복사만 하고, ⌘V로 붙여넣으면 됩니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !ui.accessibilityTrusted {
                        Button("권한 허용…") {
                            ClipboardMonitor.requestAccessibility()
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .controlSize(.small)
                    }
                }
            }

            Section("기록하지 않을 앱") {
                Text("이 앱이 앞에 있을 때 복사한 내용은 저장하지 않습니다. 비밀번호 관리자가 ‘숨김’으로 표시한 항목은 목록과 상관없이 항상 건너뜁니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    TextField("번들 ID (예: com.apple.keychainaccess)", text: $ui.newBundleID)
                    Button("추가") {
                        addBundleID(ui.newBundleID)
                        ui.newBundleID = ""
                    }
                    .disabled(ui.newBundleID.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button("앱 선택…") { chooseApp() }
                }
                ForEach(settingsStore.settings.clipboardHistory.excludedBundleIDs, id: \.self) { id in
                    HStack {
                        Text(Self.appName(for: id).map { "\($0) (\(id))" } ?? id)
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button(role: .destructive) {
                            settingsStore.settings.clipboardHistory.excludedBundleIDs.removeAll { $0 == id }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                    }
                }
                Button("기본 목록으로 되돌리기") {
                    settingsStore.settings.clipboardHistory.excludedBundleIDs = ClipboardHistorySettings.defaultExcludedBundleIDs
                }
                .controlSize(.small)
                .disabled(settingsStore.settings.clipboardHistory.excludedBundleIDs == ClipboardHistorySettings.defaultExcludedBundleIDs)
            }
        }
        .formStyle(.grouped)
        .onAppear { ui.accessibilityTrusted = ClipboardMonitor.isAccessibilityTrusted }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            ui.accessibilityTrusted = ClipboardMonitor.isAccessibilityTrusted
        }
    }

    private func addBundleID(_ raw: String) {
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, !id.contains(" ") else { return }
        var list = settingsStore.settings.clipboardHistory.excludedBundleIDs
        guard !list.contains(where: { $0.caseInsensitiveCompare(id) == .orderedSame }) else { return }
        list.append(id)
        settingsStore.settings.clipboardHistory.excludedBundleIDs = list
    }

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "기록 제외"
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
