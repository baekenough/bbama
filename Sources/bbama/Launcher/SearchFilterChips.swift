import SwiftUI

/// One active date / folder filter returned by the core (`최근7일`, `폴더:위탁` …).
/// Extension filters (`.pdf`) are shown by the launcher's own extension chips instead.
struct SearchFilterChipDTO: Decodable, Sendable, Hashable {
    /// `date` | `folder`
    let kind: String
    let label: String

    var symbolName: String {
        switch kind {
        case "date": return "calendar"
        case "folder": return "folder"
        default: return "line.3.horizontal.decrease"
        }
    }
}

/// Small chips shown above the results while date / folder filter tokens are in the query.
struct SearchFilterChipsBar: View {
    let chips: [SearchFilterChipDTO]

    var body: some View {
        if !chips.isEmpty {
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                ForEach(chips, id: \.self) { chip in
                    HStack(spacing: 4) {
                        Image(systemName: chip.symbolName)
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(chip.label)
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.12))
                    .clipShape(Capsule())
                }
                Spacer(minLength: 8)
                Text("문서만 · 검색어에서 지우면 해제")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.top, 2)
            .padding(.bottom, 5)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("검색 필터: " + chips.map(\.label).joined(separator: ", "))
        }
    }
}
