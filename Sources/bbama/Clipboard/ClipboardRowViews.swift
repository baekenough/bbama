import AppKit
import SwiftUI

/// Pieces of a clipboard-history row in the launcher (kept here so LauncherView only needs one line per slot).
@MainActor
enum ClipboardRowViews {
    @ViewBuilder
    static func icon(_ entry: ClipboardEntry, appScanner: AppBundleScanner) -> some View {
        switch entry.kind {
        case .files:
            if let first = entry.files.first {
                Image(nsImage: appScanner.icon(for: first))
                    .resizable()
                    .frame(width: 30, height: 30)
            }
        case .text:
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.teal.opacity(0.16))
                    .frame(width: 30, height: 30)
                Image(systemName: "doc.on.clipboard")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.teal)
            }
        }
    }

    static func title(_ entry: ClipboardEntry) -> some View {
        Text(ClipboardSearch.title(of: entry))
            .font(.system(size: 13.5, weight: .semibold))
            .lineLimit(1)
            .truncationMode(.tail)
    }

    static func detail(_ entry: ClipboardEntry) -> some View {
        Text(ClipboardSearch.detail(of: entry))
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    /// "붙여넣기 ↩" when ↩ will paste, "복사 ↩" when it can only copy (setting off or no Accessibility).
    static func badge(pasteOnEnter: Bool) -> some View {
        let canPaste = pasteOnEnter && ClipboardMonitor.isAccessibilityTrusted
        return Text(canPaste ? "붙여넣기 ↩" : "복사 ↩")
            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
            .foregroundStyle(.teal)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color.teal.opacity(0.12))
            .clipShape(Capsule())
            .help(canPaste
                  ? "↩ 이전 앱에 붙여넣기 · ⌘↩ 복사만"
                  : "클립보드에 복사합니다. 바로 붙여넣으려면 설정 → 클립보드에서 손쉬운 사용 권한을 허용하세요.")
    }
}
