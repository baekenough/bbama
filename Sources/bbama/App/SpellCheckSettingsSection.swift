import SwiftUI

/// Settings → 일반: launcher spell check ("맞춤법 <문장>"). The Naver engine sends the text to Naver, so it is opt-in.
struct SpellCheckSettingsSection: View {
    @ObservedObject var settingsStore: SettingsStore

    var body: some View {
        Section("맞춤법 검사") {
            Picker("검사기", selection: $settingsStore.settings.spellCheckEngine) {
                ForEach(SpellCheckEngine.allCases) { engine in
                    Text(engine.label).tag(engine)
                }
            }
            .onChange(of: settingsStore.settings.spellCheckEngine) { _, _ in
                SpellCheckService.shared.clearCache()
            }
            Text(note)
                .font(.caption)
                .foregroundStyle(settingsStore.settings.spellCheckEngine == .naver ? .orange : .secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var note: String {
        let usage = "런처에 「맞춤법 문장」을 입력하면 고친 문장과 고친 곳이 나오고, ↩로 복사합니다. 「맞춤법」만 입력하면 복사해 둔 글을 검사합니다. 한 번에 500자까지, 입력을 멈추고 0.6초 뒤에 검사합니다."
        switch settingsStore.settings.spellCheckEngine {
        case .off:
            return usage
        case .local:
            return usage + " macOS에 들어 있는 한국어 사전으로 이 Mac 안에서만 검사합니다(글이 밖으로 나가지 않음). 틀린 단어는 찾지만 띄어쓰기와 문법은 보지 않습니다."
        case .naver:
            return usage + " 직접 입력한 문장만 네이버(search.naver.com)로 전송됩니다. 클립보드의 글은 항상 Mac에서만 검사합니다. 개인정보나 회사 기밀이 든 글은 넣지 마세요. 네이버가 공식 API로 제공하는 기능이 아니라 검색 화면의 검사기를 그대로 쓰는 방식이라, 네이버가 화면을 바꾸면 동작하지 않을 수 있습니다. 띄어쓰기와 표준어까지 고쳐 줍니다."
        }
    }
}
