import AppKit
import SwiftUI

/// Pieces of a snippet row in the launcher (kept here so LauncherView only needs one line per slot).
@MainActor
enum SnippetRowViews {
    static func icon(_ match: SnippetMatch) -> some View {
        let symbol: String
        switch match.kind {
        case .snippet: symbol = "text.insert"
        case .create: symbol = "plus.square.on.square"
        case .openSettings: symbol = "gearshape"
        }
        let isSnippet = match.snippet != nil
        return ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.indigo.opacity(isSnippet ? 0.16 : 0.10))
                .frame(width: 30, height: 30)
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color.indigo)
        }
        .background(SnippetSettingsOpenerCapture())
    }

    @ViewBuilder
    static func title(_ match: SnippetMatch) -> some View {
        switch match.kind {
        case .snippet(let s):
            HStack(spacing: 6) {
                Text(s.displayName)
                    .font(.system(size: 13.5, weight: .semibold))
                    .lineLimit(1)
                if !s.keyword.isEmpty && s.keyword != s.displayName {
                    Text(s.keyword)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        case .create(let keyword, _):
            HStack(spacing: 4) {
                Text(keyword)
                    .font(.system(size: 13.5, weight: .semibold, design: .monospaced))
                Text("스니펫 만들기 — 클립보드 내용으로")
                    .font(.system(size: 13.5, weight: .semibold))
            }
            .lineLimit(1)
        case .openSettings:
            Text("설정에서 스니펫 추가…")
                .font(.system(size: 13.5, weight: .semibold))
                .lineLimit(1)
        }
    }

    static func detail(_ match: SnippetMatch) -> some View {
        let text: String
        switch match.kind {
        case .snippet(let s): text = SnippetSearch.preview(s.text)
        case .create(_, let clip): text = "저장할 내용: " + SnippetSearch.preview(clip, maxLength: 40)
        case .openSettings(let empty):
            text = empty
                ? "아직 스니펫이 없어요 · 키워드와 내용을 넣어 두면 ;키워드로 바로 붙여넣어요"
                : "키워드와 내용을 넣어 새 스니펫을 만들어요"
        }
        return Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    static func badge(_ match: SnippetMatch) -> some View {
        let label: String
        let help: String
        switch match.kind {
        case .snippet:
            let canPaste = SnippetCenter.isAccessibilityTrusted
            label = canPaste ? "붙여넣기 ↩" : "복사 ↩"
            help = canPaste
                ? "↩ 이전 앱에 붙여넣기 · ⌘↩ 복사만"
                : "클립보드에 복사합니다. 바로 붙여넣으려면 설정 → 스니펫 → 고급에서 손쉬운 사용 권한을 허용하세요."
        case .create:
            label = "저장 ↩"
            help = "지금 클립보드 내용을 이 키워드로 저장합니다"
        case .openSettings:
            label = "열기 ↩"
            help = "설정 → 스니펫을 엽니다"
        }
        return Text(label)
            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
            .foregroundStyle(.indigo)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color.indigo.opacity(0.12))
            .clipShape(Capsule())
            .help(help)
    }
}
