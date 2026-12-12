import SwiftUI

/// Settings > 일반 > 웹 검색 키워드: edit the Alfred-style "<keyword> <text>" web searches.
struct WebSearchSettingsSection: View {
    @ObservedObject var settingsStore: SettingsStore

    var body: some View {
        let issues = WebSearchMatcher.validationIssues(for: settingsStore.settings.webSearchKeywords)

        Section("웹 검색 키워드") {
            Text("런처에 \"키워드 검색어\"를 입력하면 맨 위에 웹 검색이 나타납니다 (예: n 견적서 양식). URL의 {query} 자리에 검색어가 들어갑니다.")
                .font(.caption)
                .foregroundStyle(.secondary)

            ForEach($settingsStore.settings.webSearchKeywords) { $entry in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Toggle("", isOn: $entry.enabled)
                            .labelsHidden()
                            .help("사용")
                        TextField("키워드", text: $entry.keyword, prompt: Text("n"))
                            .labelsHidden()
                            .frame(width: 52)
                        TextField("이름", text: $entry.name, prompt: Text("네이버"))
                            .labelsHidden()
                            .frame(width: 80)
                        TextField("URL", text: $entry.urlTemplate, prompt: Text("https://example.com/search?q={query}"))
                            .labelsHidden()
                        Button(role: .destructive) {
                            let id = entry.id
                            settingsStore.settings.webSearchKeywords.removeAll { $0.id == id }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .help("삭제")
                    }
                    if let issue = issues[entry.id] {
                        Text(issue)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }

            HStack {
                Button("키워드 추가") {
                    settingsStore.settings.webSearchKeywords.append(
                        WebSearchKeyword(keyword: "", name: "", urlTemplate: "https://")
                    )
                }
                .controlSize(.small)
                Spacer()
                Button("기본값으로") {
                    settingsStore.settings.webSearchKeywords = WebSearchKeyword.defaults
                }
                .controlSize(.small)
            }
        }
    }
}
