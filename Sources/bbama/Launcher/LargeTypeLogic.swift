import AppKit

/// Text rules for "크게 보기" (Alfred's Large Type): what to show and how to make it easy to read aloud.
enum LargeTypeText {
    /// Longer texts are cut; Large Type is for something you read at a glance or read out loud.
    static let maxCharacters = 1_000

    /// Trimmed text to show, or nil when there is nothing to show.
    static func prepare(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.count > maxCharacters { return String(trimmed.prefix(maxCharacters)) + "…" }
        return trimmed
    }

    /// What ⌘L shows: text selected in the search field, else the selected row's text, else the query.
    static func choose(selection: String?, row: String?, query: String) -> String? {
        for candidate in [selection, row, query] {
            if let candidate, let text = prepare(candidate) { return text }
        }
        return nil
    }

    /// Groups a bare Korean phone number so it is easy to read out: 01012345678 -> "010 1234 5678" (joined with
    /// no-break spaces so it stays on one line),
    /// 0212345678 -> "02 1234 5678", 15881234 -> "1588 1234". Anything else is returned unchanged.
    static func readable(_ text: String) -> String {
        guard !text.isEmpty, text.allSatisfy({ $0.isASCII && $0.isNumber }) else { return text }
        let d = Array(text)
        func group(_ sizes: [Int]) -> String {
            var out: [String] = []
            var i = 0
            for size in sizes {
                out.append(String(d[i..<(i + size)]))
                i += size
            }
            return out.joined(separator: "\u{00A0}") // no-break space: the number never wraps
        }
        switch d.count {
        case 8 where ["15", "16", "18"].contains(String(d[0..<2])):
            return group([4, 4])
        case 9 where text.hasPrefix("02"):
            return group([2, 3, 4])
        case 10 where text.hasPrefix("02"):
            return group([2, 4, 4])
        case 10 where text.hasPrefix("0"):
            return group([3, 3, 4])
        case 11 where text.hasPrefix("0"):
            return group([3, 4, 4])
        default:
            return text
        }
    }
}

/// Picks the largest font that fits the text on the screen without breaking a word across lines.
enum LargeTypeLayout {
    static let maxFontSize: CGFloat = 200
    static let minFontSize: CGFloat = 18
    /// Space between the text and the edge of the dark box.
    static let padding: CGFloat = 36

    static func font(size: CGFloat) -> NSFont {
        .systemFont(ofSize: size, weight: .semibold)
    }

    static func attributed(_ text: String, fontSize: CGFloat, color: NSColor = .white) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byWordWrapping
        return NSAttributedString(string: text, attributes: [
            .font: font(size: fontSize),
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ])
    }

    /// Size of `text` wrapped to `width` at `fontSize`.
    static func measure(_ text: String, fontSize: CGFloat, width: CGFloat) -> CGSize {
        let rect = attributed(text, fontSize: fontSize).boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        return CGSize(width: ceil(rect.width), height: ceil(rect.height))
    }

    /// Width of the longest word (a run without spaces or line breaks) on one line.
    static func longestWordWidth(_ text: String, fontSize: CGFloat) -> CGFloat {
        let words = text.split(whereSeparator: { $0 == " " || $0.isNewline })
        let f = font(size: fontSize)
        return words.map { ceil((String($0) as NSString).size(withAttributes: [.font: f]).width) }.max() ?? 0
    }

    /// Largest whole font size whose wrapped text fits in `bounds` (text area, padding excluded) with every
    /// word on a single line. Falls back to `minFontSize` (wrapping inside words) for very long text.
    static func fit(_ text: String, in bounds: CGSize) -> (fontSize: CGFloat, textSize: CGSize) {
        func fits(_ size: CGFloat) -> Bool {
            guard longestWordWidth(text, fontSize: size) <= bounds.width else { return false }
            return measure(text, fontSize: size, width: bounds.width).height <= bounds.height
        }
        var lo = Int(minFontSize)
        var hi = Int(maxFontSize)
        var best = lo
        guard bounds.width > 0, bounds.height > 0 else {
            return (minFontSize, measure(text, fontSize: minFontSize, width: max(bounds.width, 1)))
        }
        while lo <= hi {
            let mid = (lo + hi) / 2
            if fits(CGFloat(mid)) {
                best = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        let size = CGFloat(best)
        return (size, measure(text, fontSize: size, width: bounds.width))
    }

    /// Text area for a screen: most of the visible frame, minus the box padding.
    static func textBounds(forScreen frame: CGRect) -> CGSize {
        CGSize(width: max(frame.width * 0.88 - padding * 2, 1), height: max(frame.height * 0.8 - padding * 2, 1))
    }
}
