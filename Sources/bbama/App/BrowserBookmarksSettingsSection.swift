import SwiftUI

@MainActor
private final class BookmarkSettingsState: ObservableObject {
    @Published var infos: [BrowserBookmarkLibrary.SourceInfo] = []
}

/// Settings → 인덱싱 → 「브라우저 북마크」.
struct BrowserBookmarksSettingsSection: View {
    @ObservedObject var settingsStore: SettingsStore
    @StateObject private var ui = BookmarkSettingsState()

    private var settings: Binding<BrowserBookmarkSettings> { $settingsStore.settings.browserBookmarks }

    var body: some View {
        Section("브라우저 북마크") {
            Toggle("북마크도 검색 결과에 보여주기", isOn: settings.enabled)
            Text("제목이나 주소가 맞는 북마크를 최대 3개까지 함께 보여줍니다. `bm 검색어` 또는 `북마크 검색어`로 북마크만 볼 수 있어요. ↩ 이미 떠 있는 브라우저에서 열기(가져온 브라우저 우선) · ⌘↩ 기본 브라우저로 열기 · ⌘C 주소 복사.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle("방문 기록도 검색", isOn: settings.includeHistory)
                .disabled(!settingsStore.settings.browserBookmarks.enabled)
            Text("Chrome 계열 브라우저의 방문 기록 사본을 이 Mac 안에서만 읽습니다 (최근 3,000개, 브라우저 파일은 수정하지 않음).")
                .font(.caption)
                .foregroundStyle(.secondary)

            if ui.infos.isEmpty && settingsStore.settings.browserBookmarks.enabled {
                Text("북마크 파일을 찾는 중이거나, 지원하는 브라우저가 없습니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(ui.infos) { info in
                    Toggle(isOn: sourceBinding(info.source.id)) {
                        HStack(spacing: 6) {
                            Text(info.source.displayName)
                            Text(Self.statusText(info, includeHistory: settingsStore.settings.browserBookmarks.includeHistory))
                                .font(.caption)
                                .foregroundStyle(Self.isProblem(info) ? .orange : .secondary)
                        }
                    }
                    .disabled(!settingsStore.settings.browserBookmarks.enabled)
                }
            }
        }
        .onAppear(perform: reload)
        .onChange(of: settingsStore.settings.browserBookmarks) { _, _ in reload() }
    }

    private func reload() {
        ui.infos = BrowserBookmarkLibrary.shared.sourceInfos()
        BrowserBookmarkLibrary.shared.refresh(settings: settingsStore.settings.browserBookmarks, alwaysNotify: true) {
            Task { @MainActor in ui.infos = BrowserBookmarkLibrary.shared.sourceInfos() }
        }
    }

    private func sourceBinding(_ id: String) -> Binding<Bool> {
        Binding(
            get: { settingsStore.settings.browserBookmarks.isSourceEnabled(id) },
            set: { on in
                var list = settingsStore.settings.browserBookmarks.disabledSourceIDs.filter { $0 != id }
                if !on { list.append(id) }
                settingsStore.settings.browserBookmarks.disabledSourceIDs = list
            }
        )
    }

    static func isProblem(_ info: BrowserBookmarkLibrary.SourceInfo) -> Bool {
        info.bookmarks == .permissionDenied || info.bookmarks == .failed
    }

    static func statusText(_ info: BrowserBookmarkLibrary.SourceInfo, includeHistory: Bool) -> String {
        var text: String
        switch info.bookmarks {
        case .notLoaded: text = "확인 전"
        case .ok(let count): text = "북마크 \(count.groupedString)개"
        case .permissionDenied: text = "읽기 권한 없음 (시스템 설정 → 개인정보 보호 및 보안 → 전체 디스크 접근 권한)"
        case .failed: text = "북마크 파일을 읽지 못함"
        }
        if includeHistory, info.source.historyPath != nil {
            switch info.history {
            case .ok(let count): text += " · 기록 \(count.groupedString)개"
            case .permissionDenied, .failed: text += " · 기록 못 읽음"
            case .notLoaded: break
            }
        }
        return text
    }
}
