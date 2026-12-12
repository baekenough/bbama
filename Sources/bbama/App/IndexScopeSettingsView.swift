import AppKit
import SwiftUI

// ObservableObject instead of the State property wrapper (see SettingsViewUIState).
@MainActor
final class IndexScopeUIState: ObservableObject {
    @Published var newIncludedDir: String = ""
    @Published var message: String? = nil
}

/// Settings > 인덱싱: extra folders to scan (cloud folders such as ~/OneDrive) and
/// per-name switches for the default exclusions.
struct IndexScopeSettingsSections: View {
    @ObservedObject var settingsStore: SettingsStore
    @StateObject private var ui = IndexScopeUIState()

    var body: some View {
        Section("추가 포함 폴더 (OneDrive · Google Drive · Dropbox · iCloud 등)") {
            Text("홈 폴더 외에 함께 검색할 폴더입니다. 클라우드 폴더는 ~/Library/CloudStorage 안에 있어 기본으로는 검색되지 않으니 여기에 추가하세요. '온라인 전용' 파일은 내려받지 않고 파일명·경로만 색인합니다.")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                TextField("포함할 폴더 경로 (예: ~/OneDrive)", text: $ui.newIncludedDir)
                Button("추가") {
                    addIncluded(ui.newIncludedDir)
                    ui.newIncludedDir = ""
                }
                .disabled(ui.newIncludedDir.trimmingCharacters(in: .whitespaces).isEmpty)
                Button("폴더 선택…") {
                    chooseFolders()
                }
            }

            if let message = ui.message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            ForEach(settingsStore.settings.extraIncludedDirs, id: \.self) { dir in
                HStack {
                    Text((dir as NSString).abbreviatingWithTildeInPath).font(.caption).lineLimit(1)
                    Spacer()
                    Button(role: .destructive) {
                        settingsStore.settings.extraIncludedDirs.removeAll { $0 == dir }
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                }
            }
        }

        Section("기본 제외 폴더 (체크 = 제외)") {
            Text("이 이름의 폴더는 어느 위치에 있든 건너뜁니다. 업무 폴더 안의 logs·temp·Pictures 같은 폴더도 검색하려면 체크를 해제하세요.")
                .font(.caption)
                .foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 120))], alignment: .leading, spacing: 6) {
                ForEach(IndexingCoordinator.defaultExcludedDirNames, id: \.self) { name in
                    Toggle(name, isOn: excludeBinding(name))
                        .toggleStyle(.checkbox)
                        .font(.caption)
                }
            }
            if !settingsStore.settings.disabledDefaultExcludes.isEmpty {
                Button("기본값으로 되돌리기") {
                    settingsStore.settings.disabledDefaultExcludes = []
                }
                .controlSize(.small)
            }
        }
    }

    private func excludeBinding(_ name: String) -> Binding<Bool> {
        Binding(
            get: { !settingsStore.settings.disabledDefaultExcludes.contains(name) },
            set: { excluded in
                if excluded {
                    settingsStore.settings.disabledDefaultExcludes.removeAll { $0 == name }
                } else if !settingsStore.settings.disabledDefaultExcludes.contains(name) {
                    settingsStore.settings.disabledDefaultExcludes.append(name)
                }
            }
        )
    }

    private func addIncluded(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var expanded = (trimmed as NSString).expandingTildeInPath
        if expanded.count > 1 && expanded.hasSuffix("/") { expanded.removeLast() }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue else {
            ui.message = "폴더를 찾을 수 없습니다: \(trimmed)"
            return
        }
        ui.message = nil
        if !settingsStore.settings.extraIncludedDirs.contains(expanded) {
            settingsStore.settings.extraIncludedDirs.append(expanded)
        }
    }

    private func chooseFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "포함"
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory())
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            addIncluded(url.path)
        }
    }
}
