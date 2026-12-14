import AppKit
import SwiftUI

/// Pieces of a snippet row in the launcher (kept here so LauncherView only needs one line per slot).
@MainActor
enum SnippetRowViews {
    static func icon(_ match: SnippetMatch) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.indigo.opacity(match.snippet == nil ? 0.08 : 0.16))
                .frame(width: 30, height: 30)
            Image(systemName: match.snippet == nil ? "text.badge.plus" : "text.insert")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(match.snippet == nil ? Color.secondary : Color.indigo)
        }
    }

    @ViewBuilder
    static func title(_ match: SnippetMatch) -> some View {
        if let s = match.snippet {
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
        } else {
            Text(match.hint ?? "")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    static func detail(_ match: SnippetMatch) -> some View {
        Text(match.snippet.map { SnippetSearch.preview($0.text) } ?? "설정 → 스니펫에서 키워드와 내용을 추가하면 여기서 바로 넣을 수 있습니다")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    @ViewBuilder
    static func badge(_ match: SnippetMatch) -> some View {
        if match.snippet != nil {
            let canPaste = SnippetCenter.isAccessibilityTrusted
            Text(canPaste ? "붙여넣기 ↩" : "복사 ↩")
                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                .foregroundStyle(.indigo)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.indigo.opacity(0.12))
                .clipShape(Capsule())
                .help(canPaste
                      ? "↩ 이전 앱에 붙여넣기 · ⌘↩ 복사만"
                      : "클립보드에 복사합니다. 바로 붙여넣으려면 설정 → 스니펫에서 손쉬운 사용 권한을 허용하세요.")
        } else {
            EmptyView()
        }
    }
}
