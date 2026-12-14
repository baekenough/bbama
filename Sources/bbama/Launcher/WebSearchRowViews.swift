import SwiftUI

/// Offline site badge for web search rows (no favicon download): 네이버 N, 구글 G, 유튜브 ▶,
/// anything else the first letter of its name.
struct WebSearchSiteIcon: View {
    let match: WebSearchMatch

    private enum Site { case naver, google, youtube, other }

    private var site: Site {
        let host = match.url.host?.lowercased() ?? ""
        if host == "naver.com" || host.hasSuffix(".naver.com") { return .naver }
        if host == "youtube.com" || host.hasSuffix(".youtube.com") || host == "youtu.be" { return .youtube }
        if host == "google.com" || host.hasSuffix(".google.com") || host == "google.co.kr" || host.hasSuffix(".google.co.kr") { return .google }
        return .other
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(fill)
                .frame(width: 30, height: 30)
            switch site {
            case .youtube:
                Image(systemName: "play.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
            case .google:
                Text("G")
                    .font(.system(size: 17, weight: .bold, design: .rounded))
                    .foregroundStyle(
                        LinearGradient(
                            colors: [Color(red: 0.26, green: 0.52, blue: 0.96), Color(red: 0.92, green: 0.26, blue: 0.21),
                                     Color(red: 0.98, green: 0.74, blue: 0.02), Color(red: 0.20, green: 0.66, blue: 0.33)],
                            startPoint: .topLeading, endPoint: .bottomTrailing
                        )
                    )
            case .naver:
                Text("N")
                    .font(.system(size: 16, weight: .heavy, design: .rounded))
                    .foregroundStyle(.white)
            case .other:
                Text(initial)
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
            }
        }
        .overlay {
            if site == .google {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                    .frame(width: 30, height: 30)
            }
        }
    }

    private var fill: Color {
        switch site {
        case .naver: Color(red: 0.01, green: 0.78, blue: 0.35) // #03C75A
        case .youtube: Color(red: 1.0, green: 0.0, blue: 0.0)
        case .google: Color.white
        case .other: Color.gray.opacity(0.75)
        }
    }

    private var initial: String {
        let source = match.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return source.first.map { String($0).uppercased() } ?? "?"
    }
}

/// Second line and trailing badge of a web search row.
enum WebSearchRowText {
    /// Web search rows use the site badge, short domain and ⌘N badge (the plain globe style stays as the fallback case).
    static let usesSiteStyle = true

    static func detail(_ match: WebSearchMatch) -> String {
        match.fallbackRank == nil
            ? "Enter를 눌러 브라우저에서 열기 · \(match.url.host ?? "")"
            : "브라우저에서 열기 · \(WebSearchFallback.displayDomain(match.url))"
    }

    /// Explicit keyword search: 「웹 ↩」. Fallback rows: 「↩」 on the selected one, 「⌘N」 on the others.
    static func badge(_ match: WebSearchMatch, isSelected: Bool) -> String {
        guard let rank = match.fallbackRank else { return "웹 ↩" }
        return isSelected ? "↩" : "⌘\(rank)"
    }
}
