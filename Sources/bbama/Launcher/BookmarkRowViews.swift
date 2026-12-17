import SwiftUI

/// Launcher row pieces for browser bookmarks and history (kept out of LauncherView to keep that file's diff small).
enum BookmarkRowViews {
    static func sectionTitle(_ bookmark: BrowserBookmark) -> String {
        bookmark.origin == .history ? "방문 기록" : "북마크"
    }

    @ViewBuilder
    static func icon(_ bookmark: BrowserBookmark) -> some View {
        let tint: Color = bookmark.origin == .history ? .gray : .indigo
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(tint.opacity(0.16))
                .frame(width: 30, height: 30)
            Image(systemName: bookmark.origin == .history ? "clock.arrow.circlepath" : "bookmark.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tint)
        }
    }

    static func title(_ bookmark: BrowserBookmark) -> some View {
        Text(bookmark.displayTitle)
            .font(.system(size: 13.5, weight: .medium))
            .lineLimit(1)
    }

    /// "naver.com · 북마크바 › 업무 · Chrome"
    static func detailText(_ bookmark: BrowserBookmark) -> String {
        var parts = [bookmark.displayHost]
        if !bookmark.folderPath.isEmpty { parts.append(bookmark.folderPath) }
        if bookmark.origin == .history, bookmark.visitCount > 0 { parts.append("\(bookmark.visitCount)회 방문") }
        parts.append(bookmark.browserName)
        return parts.joined(separator: " · ")
    }

    static func detail(_ bookmark: BrowserBookmark) -> some View {
        Text(detailText(bookmark))
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .help("\(bookmark.url)\n↩ 떠 있는 브라우저에서 열기(\(bookmark.browserName) 우선) · ⌘↩ 기본 브라우저로 열기 · ⌘C 주소 복사")
    }

    static func badge(_ bookmark: BrowserBookmark) -> some View {
        let tint: Color = bookmark.origin == .history ? .gray : .indigo
        return Text(bookmark.origin == .history ? "기록" : "북마크")
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.12))
            .clipShape(Capsule())
    }
}
