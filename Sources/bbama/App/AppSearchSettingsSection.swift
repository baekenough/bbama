import AppKit
import SwiftUI

// ObservableObject instead of the State property wrapper (see SettingsViewUIState).
@MainActor
final class AppSearchSettingsUIState: ObservableObject {
    @Published var newFolder: String = ""
    @Published var message: String? = nil
}

/// Settings > 일반: extra folders searched for apps.
struct AppSearchSettingsSection: View {
    @ObservedObject var settingsStore: SettingsStore
    @StateObject private var ui = AppSearchSettingsUIState()

    var body: some View {
        Section("앱 검색 폴더") {
            Text("응용 프로그램 폴더와 macOS 기본 앱, Spotlight가 색인한 다른 위치의 앱은 자동으로 찾습니다. 그래도 나오지 않는 앱이 있으면 그 앱이 든 폴더를 추가하세요 (하위 폴더 3단계까지 찾습니다).")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                TextField("앱이 있는 폴더 경로 (예: ~/Games)", text: $ui.newFolder)
                Button("추가") {
                    add(ui.newFolder)
                    ui.newFolder = ""
                }
                .disabled(ui.newFolder.trimmingCharacters(in: .whitespaces).isEmpty)
                Button("폴더 선택…") {
                    chooseFolders()
                }
            }

            if let message = ui.message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            ForEach(settingsStore.settings.appSearchDirs, id: \.self) { dir in
                HStack {
                    Text((dir as NSString).abbreviatingWithTildeInPath).font(.caption).lineLimit(1)
                    Spacer()
                    Button(role: .destructive) {
                        settingsStore.settings.appSearchDirs.removeAll { $0 == dir }
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
    }

    private func add(_ raw: String) {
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
        if !settingsStore.settings.appSearchDirs.contains(expanded) {
            settingsStore.settings.appSearchDirs.append(expanded)
        }
    }

    private func chooseFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "추가"
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory())
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            add(url.path)
        }
    }
}
