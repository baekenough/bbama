import SwiftUI

/// Pieces of an emoji row in the launcher list.
enum EmojiRowViews {
    static func icon(_ match: EmojiMatch) -> some View {
        Text(match.emoji)
            .font(.system(size: 22))
            .frame(width: 30, height: 30)
    }

    static func title(_ match: EmojiMatch) -> some View {
        HStack(spacing: 6) {
            Text(match.entry.koName)
                .font(.system(size: 13.5, weight: .semibold))
                .lineLimit(1)
            Text(match.entry.enName)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    static func detail(_ match: EmojiMatch) -> some View {
        Text(match.entry.koKeywords.prefix(6).joined(separator: " · "))
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    static func badge() -> some View {
        Text(AXIsProcessTrusted() ? "붙여넣기 ↩" : "복사 ↩")
            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
            .foregroundStyle(.pink)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color.pink.opacity(0.12))
            .clipShape(Capsule())
            .help("↩ 붙여넣기 · ⌘↩ 복사만")
    }
}
