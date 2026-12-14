import SwiftUI

/// Launcher helper rows that work like the calculator (↩ copies `result`) but are not calculations:
/// spell check, character counts, 한/영 typo fixes, unit conversion. Each kind gets its own section,
/// icon, badge and hint so the rows are not labelled 「계산기」.
///
/// The core sends these as `{"kind": "tool", "tool": "<raw value>", ...}`; Swift features build them
/// directly with `.tool(kind:expression:result:score:)`. An unknown `tool` value falls back to a plain
/// calculator row, so an older or newer core never breaks decoding.
enum InstantToolKind: String, Sendable, CaseIterable {
    case spellCheck = "spell_check"
    case charCount = "char_count"
    case hangulTypo = "hangul_typo"
    case unitConvert = "unit_convert"

    /// Section header above the rows.
    var section: String {
        switch self {
        case .spellCheck: return "맞춤법"
        case .charCount: return "글자 수"
        case .hangulTypo: return "한/영 변환"
        case .unitConvert: return "단위 변환"
        }
    }

    /// Small capsule on the right of the row.
    var badge: String {
        switch self {
        case .spellCheck: return "맞춤법"
        case .charCount: return "글자 수"
        case .hangulTypo: return "한/영"
        case .unitConvert: return "단위"
        }
    }

    /// Second line of the row: what ↩ does.
    var hint: String {
        switch self {
        case .spellCheck: return "↩ 고친 문장 복사"
        case .charCount: return "↩ 숫자 복사"
        case .hangulTypo: return "↩ 바꾼 글자 복사"
        case .unitConvert: return "↩ 결과 복사"
        }
    }

    /// SF Symbol shown in the row icon.
    var symbol: String {
        switch self {
        case .spellCheck: return "textformat.abc"
        case .charCount: return "character.cursor.ibeam"
        case .hangulTypo: return "keyboard"
        case .unitConvert: return "ruler"
        }
    }

    /// Point size of the symbol (「가나다」 in Korean is wider than the other symbols).
    var symbolSize: CGFloat { self == .spellCheck ? 11 : 14 }

    var tint: Color {
        switch self {
        case .spellCheck: return .green
        case .charCount: return .teal
        case .hangulTypo: return .indigo
        case .unitConvert: return .brown
        }
    }

    /// Status line after ↩ copies the result.
    func copiedStatus(_ result: String) -> String {
        let shown = result.count > 40 ? String(result.prefix(40)) + "…" : result
        switch self {
        case .spellCheck: return "고친 문장 '\(shown)' 복사됨"
        case .charCount: return "'\(shown)' 복사됨"
        case .hangulTypo: return "바꾼 글자 '\(shown)' 복사됨"
        case .unitConvert: return "변환 결과 '\(shown)' 복사됨"
        }
    }
}
