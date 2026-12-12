//! Korean money helpers for the launcher calculator.
//!
//! - Korean unit amounts: `1억2천`, `3억 5천만`, `1,500만원`, `12만5천`, `1.5억` are read as numbers
//!   and can be used in arithmetic (`1억2천 + 500만`).
//! - VAT split: `1298000 부가세` / `1,298,000 vat` / `부가세 1298000` treat the amount as a VAT-inclusive
//!   total and show 공급가액 · 세액 · 합계.
//! - VAT gross-up: `공급가 1180000` / `1180000 +부가세` / `1180000 + vat` treat the amount as 공급가액.
//! - Amount in words: `1298000 한글` → `일금 일백이십구만팔천원정`, plus `금 … 원정 (₩…)` and the
//!   한자 갖은자 form (`金 壹佰貳拾玖萬捌仟圓整`).
//!
//! Rounding (all integer 원 arithmetic, no floating point):
//! - Split (합계 → 공급가액): 세액 = 합계 ÷ 11 with 원 미만 절사, 공급가액 = 합계 − 세액, so the three
//!   numbers always add up exactly (1,298,000 → 1,180,000 + 118,000). This is the exact inverse of the
//!   gross-up rule below: whenever some 공급가액 grosses up to the 합계, the split returns that 공급가액.
//!   (Equivalently 공급가액 = 합계 ÷ 1.1 rounded up to the 원.)
//! - Gross-up (공급가액 → 합계): 세액 = 공급가액 × 10% with 원 미만 절사 (HomeTax 세액 자동계산과 같은 방식),
//!   합계 = 공급가액 + 세액.
//!
//! Korean unit reading: 조(10^12) / 억(10^8) / 만(10^4) are big units; 천/백/십 multiply the digits right
//! before them. A trailing 천/백/십 group written right after 억 (or 조) with no smaller big unit is read as
//! belonging to the next big unit, the way people say amounts: `1억2천` = 1억 2천만 = 120,000,000,
//! `1조5천` = 1조 5천억. After 만 it stays as written: `12만5천` = 125,000.

/// One result row: (expression shown as `= …`, result copied on Enter).
pub type MoneyRow = (String, String);

/// Entry point used by instant search. Returns rows in display order, or an empty vec.
pub fn evaluate(input: &str) -> Vec<MoneyRow> {
    let q = input.trim();
    if q.is_empty() || q.chars().count() > 80 || !q.chars().any(|c| c.is_ascii_digit()) {
        return Vec::new();
    }
    if let Some(rows) = vat_split(q) {
        return rows;
    }
    if let Some(rows) = vat_gross_up(q) {
        return rows;
    }
    if let Some(rows) = in_words(q) {
        return rows;
    }
    if let Some(row) = unit_arithmetic(q) {
        return vec![row];
    }
    Vec::new()
}

// ---------------------------------------------------------------------------------------------
// Keyword commands

const SPLIT_WORDS: &[&str] = &["부가세포함", "부가세 포함", "부가세", "부가가치세", "vat포함", "vat"];
const GROSS_PREFIX: &[&str] = &["공급가액", "공급가"];
const GROSS_SUFFIX: &[&str] = &["+부가세", "+ 부가세", "+vat", "+ vat", "부가세별도", "부가세 별도", "vat별도", "vat 별도"];
const WORDS_KEYS: &[&str] = &["한글로", "한글", "한자", "원정"];

/// Strip `word` from the start or end (ASCII case-insensitive), returning the remaining amount text.
fn strip_keyword<'a>(q: &'a str, word: &str) -> Option<&'a str> {
    let lower = q.to_lowercase();
    if lower.len() != q.len() {
        return None;
    }
    if lower.ends_with(word) {
        let rest = q[..q.len() - word.len()].trim();
        if !rest.is_empty() {
            return Some(rest);
        }
    }
    if lower.starts_with(word) {
        let rest = q[word.len()..].trim();
        if !rest.is_empty() {
            return Some(rest);
        }
    }
    None
}

fn find_amount(q: &str, words: &[&str]) -> Option<i128> {
    for w in words {
        if let Some(rest) = strip_keyword(q, w) {
            if let Some(v) = parse_amount(rest) {
                return Some(v);
            }
        }
    }
    None
}

fn vat_split(q: &str) -> Option<Vec<MoneyRow>> {
    // "+부가세" means gross-up, not split.
    if GROSS_SUFFIX.iter().any(|w| q.to_lowercase().ends_with(w)) {
        return None;
    }
    let total = find_amount(q, SPLIT_WORDS)?;
    if total <= 0 {
        return None;
    }
    let (supply, tax) = split_vat(total);
    Some(vec![
        (format!("공급가액 ({} − 세액 {})", commas(total), commas(tax)), commas(supply)),
        (format!("세액 ({} ÷ 11, 원 미만 절사)", commas(total)), commas(tax)),
        ("합계 (부가세 포함)".to_string(), commas(total)),
    ])
}

fn vat_gross_up(q: &str) -> Option<Vec<MoneyRow>> {
    let supply = find_amount(q, GROSS_SUFFIX).or_else(|| {
        GROSS_PREFIX.iter().find_map(|w| {
            let rest = q.strip_prefix(w)?.trim();
            parse_amount(rest)
        })
    })?;
    if supply <= 0 {
        return None;
    }
    let (tax, total) = gross_up_vat(supply);
    Some(vec![
        (format!("합계 ({} + 세액 {})", commas(supply), commas(tax)), commas(total)),
        (format!("세액 ({} × 10%, 원 미만 절사)", commas(supply)), commas(tax)),
        ("공급가액".to_string(), commas(supply)),
    ])
}

fn in_words(q: &str) -> Option<Vec<MoneyRow>> {
    let v = find_amount(q, WORDS_KEYS)?;
    if v <= 0 {
        return None;
    }
    let hangul = korean_words(v)?;
    let hanja = hanja_words(v)?;
    Some(vec![
        (format!("한글 금액 (₩{})", commas(v)), format!("일금 {}원정", hangul)),
        ("견적서 표기".to_string(), format!("금 {}원정 (₩{})", hangul, commas(v))),
        ("한자 갖은자".to_string(), format!("金 {}圓整", hanja)),
    ])
}

/// Plain amount with Korean units, alone or in arithmetic (`1억2천`, `1억2천 + 500만`).
/// Requires at least one Korean unit so plain numbers and plain arithmetic stay with the calculator.
fn unit_arithmetic(q: &str) -> Option<MoneyRow> {
    if !q.chars().any(is_unit_char) {
        return None;
    }
    let mut expr = String::new();
    let mut seg = String::new();
    let mut has_op = false;
    let flush = |seg: &mut String, expr: &mut String| -> Option<()> {
        let t = seg.trim();
        if !t.is_empty() {
            let v = parse_operand(t)?;
            expr.push_str(&v.to_string());
        }
        seg.clear();
        Some(())
    };
    for c in q.chars() {
        if matches!(c, '+' | '-' | '*' | '/' | '×' | '÷' | '(' | ')' | '^' | '−') {
            flush(&mut seg, &mut expr)?;
            if c != '(' && c != ')' {
                has_op = true;
            }
            expr.push(if c == '−' { '-' } else { c });
        } else {
            seg.push(c);
        }
    }
    flush(&mut seg, &mut expr)?;
    if has_op {
        let res = crate::search::calculator::evaluate_expression(&expr)?;
        Some((q.to_string(), res))
    } else {
        let v = parse_amount(q)?;
        Some((format!("{} ({})", q, korean_short(v)), commas(v)))
    }
}

// ---------------------------------------------------------------------------------------------
// VAT arithmetic

/// 합계 → (공급가액, 세액). 세액 = floor(합계 / 11), 공급가액 = 합계 − 세액.
pub fn split_vat(total: i128) -> (i128, i128) {
    let tax = total / 11;
    (total - tax, tax)
}

/// 공급가액 → (세액, 합계). 세액 = floor(공급가액 / 10).
pub fn gross_up_vat(supply: i128) -> (i128, i128) {
    let tax = supply / 10;
    (tax, supply + tax)
}

// ---------------------------------------------------------------------------------------------
// Parsing

fn is_unit_char(c: char) -> bool {
    matches!(c, '조' | '억' | '만' | '천' | '백' | '십')
}

fn big_unit(c: char) -> Option<i128> {
    match c {
        '조' => Some(1_000_000_000_000),
        '억' => Some(100_000_000),
        '만' => Some(10_000),
        _ => None,
    }
}

fn small_unit(c: char) -> Option<i128> {
    match c {
        '천' => Some(1000),
        '백' => Some(100),
        '십' => Some(10),
        _ => None,
    }
}

/// Parse a single amount: digits (commas/decimal allowed), Korean units, optional `원`/`₩`/`krw`.
/// Results are whole 원; a fractional result is rejected.
pub fn parse_amount(s: &str) -> Option<i128> {
    parse_operand(s).filter(|&v| v > 0)
}

// Zero is a valid operand even though standalone amounts must be positive.
fn parse_operand(s: &str) -> Option<i128> {
    let mut t: String = s.trim().to_string();
    for suffix in ["원", "krw", "KRW"] {
        if let Some(x) = t.strip_suffix(suffix) {
            t = x.trim_end().to_string();
        }
    }
    for prefix in ["₩", "￦"] {
        if let Some(x) = t.strip_prefix(prefix) {
            t = x.trim_start().to_string();
        }
    }
    let chars: Vec<char> = t.chars().filter(|c| !c.is_whitespace()).collect();
    if chars.is_empty() || !chars[0].is_ascii_digit() {
        return None;
    }

    // Accumulate in units of 1/1000 원 so `1.5억` works with integer math.
    const SCALE: i128 = 1000;
    let mut total: i128 = 0; // finished big-unit groups
    let mut group: i128 = 0; // current group below the next big unit
    let mut num: Option<i128> = None; // pending number (scaled)
    let mut last_big: Option<i128> = None;
    let mut saw_unit = false;
    let mut i = 0;
    while i < chars.len() {
        let c = chars[i];
        if c.is_ascii_digit() || c == '.' || c == ',' {
            if num.is_some() {
                return None;
            }
            let start = i;
            while i < chars.len() && (chars[i].is_ascii_digit() || chars[i] == '.' || chars[i] == ',') {
                i += 1;
            }
            let raw: String = chars[start..i].iter().filter(|c| **c != ',').collect();
            num = Some(parse_scaled(&raw, SCALE)?);
            continue;
        }
        if let Some(m) = small_unit(c) {
            saw_unit = true;
            let n = num.take().unwrap_or(SCALE);
            group = group.checked_add(n.checked_mul(m)?)?;
        } else if let Some(m) = big_unit(c) {
            saw_unit = true;
            if let Some(prev) = last_big {
                if m >= prev {
                    return None; // 만 … 억 is out of order
                }
            }
            let g = group.checked_add(num.take().unwrap_or(if group == 0 { SCALE } else { 0 }))?;
            total = total.checked_add(g.checked_mul(m)?)?;
            group = 0;
            last_big = Some(m);
        } else {
            return None;
        }
        i += 1;
    }
    let tail = group.checked_add(num.unwrap_or(0))?;
    if tail != 0 {
        // `1억2천` → 2천 belongs to 만; `1조5천` → 5천 belongs to 억. Plain digits after a big unit
        // (`1억 5000`) and anything after 만 stay as written.
        let lift = match last_big {
            Some(b) if group > 0 && b == 100_000_000 => 10_000,
            Some(b) if group > 0 && b == 1_000_000_000_000 => 100_000_000,
            _ => 1,
        };
        total = total.checked_add(tail.checked_mul(lift)?)?;
    }
    if !saw_unit && t.contains('.') && total % SCALE != 0 {
        return None;
    }
    if total % SCALE != 0 || total < 0 {
        return None;
    }
    let v = total / SCALE;
    if v >= 10_000_000_000_000_000 {
        return None; // 1경 이상은 지원하지 않음
    }
    Some(v)
}

fn parse_scaled(raw: &str, scale: i128) -> Option<i128> {
    let (int_part, frac_part) = match raw.split_once('.') {
        Some((a, b)) => (a, b),
        None => (raw, ""),
    };
    if int_part.is_empty() || frac_part.contains('.') || frac_part.len() > 3 {
        return None;
    }
    let ip: i128 = int_part.parse().ok()?;
    let mut fp: i128 = 0;
    if !frac_part.is_empty() {
        fp = frac_part.parse().ok()?;
        for _ in frac_part.len()..3 {
            fp *= 10;
        }
    }
    ip.checked_mul(scale)?.checked_add(fp)
}

// ---------------------------------------------------------------------------------------------
// Formatting

pub fn commas(n: i128) -> String {
    let neg = n < 0;
    let digits: Vec<char> = n.unsigned_abs().to_string().chars().collect();
    let mut out = String::new();
    for (idx, c) in digits.iter().enumerate() {
        if idx > 0 && (digits.len() - idx) % 3 == 0 {
            out.push(',');
        }
        out.push(*c);
    }
    if neg { format!("-{}", out) } else { out }
}

const BIG_NAMES: [(i128, &str, &str); 4] = [
    (1_000_000_000_000, "조", "兆"),
    (100_000_000, "억", "億"),
    (10_000, "만", "萬"),
    (1, "", ""),
];

fn words_with(v: i128, digits: &[&str; 10], small: &[&str; 3], hanja: bool) -> Option<String> {
    if v <= 0 || v >= 10_000_000_000_000_000 {
        return None;
    }
    let mut out = String::new();
    let mut rest = v;
    for (unit, ko, hj) in BIG_NAMES {
        let g = rest / unit;
        rest %= unit;
        if g == 0 {
            continue;
        }
        let parts = [(g / 1000, small[0]), (g / 100 % 10, small[1]), (g / 10 % 10, small[2]), (g % 10, "")];
        for (d, name) in parts {
            if d > 0 {
                out.push_str(digits[d as usize]);
                out.push_str(name);
            }
        }
        out.push_str(if hanja { hj } else { ko });
    }
    Some(out)
}

/// Formal amount reading with 일 before every unit: 1,298,000 → 일백이십구만팔천.
pub fn korean_words(v: i128) -> Option<String> {
    words_with(
        v,
        &["", "일", "이", "삼", "사", "오", "육", "칠", "팔", "구"],
        &["천", "백", "십"],
        false,
    )
}

/// 한자 갖은자: 1,298,000 → 壹佰貳拾玖萬捌仟.
pub fn hanja_words(v: i128) -> Option<String> {
    words_with(
        v,
        &["", "壹", "貳", "參", "肆", "伍", "陸", "柒", "捌", "玖"],
        &["仟", "佰", "拾"],
        true,
    )
}

/// Short reading for display: 120,000,000 → 1억 2,000만.
fn korean_short(v: i128) -> String {
    let mut parts = Vec::new();
    let mut rest = v;
    for (unit, ko, _) in BIG_NAMES {
        let g = rest / unit;
        rest %= unit;
        if g > 0 {
            parts.push(format!("{}{}", commas(g), ko));
        }
    }
    let s = parts.join(" ");
    format!("{}원", s)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn res(q: &str) -> Vec<String> {
        evaluate(q).into_iter().map(|r| r.1).collect()
    }

    #[test]
    fn zero_operands_do_not_relax_amount_validation() {
        assert_eq!(res("1억 * 0"), vec!["0"]);
        assert_eq!(res("0 + 1만"), vec!["10,000"]);
        assert!(res("1억 / 0").is_empty());
        assert_eq!(parse_amount("0원"), None);
    }

    #[test]
    fn parses_korean_units() {
        assert_eq!(parse_amount("1억2천"), Some(120_000_000));
        assert_eq!(parse_amount("1억2천만"), Some(120_000_000));
        assert_eq!(parse_amount("3억 5천만"), Some(350_000_000));
        assert_eq!(parse_amount("1,500만원"), Some(15_000_000));
        assert_eq!(parse_amount("12만5천"), Some(125_000));
        assert_eq!(parse_amount("1.5억"), Some(150_000_000));
        assert_eq!(parse_amount("1억 5000"), Some(100_005_000));
        assert_eq!(parse_amount("5천"), Some(5000));
        assert_eq!(parse_amount("1조5천"), Some(1_500_000_000_000));
        assert_eq!(parse_amount("1조 2억 3천만 4천"), Some(1_000_230_004_000));
        assert_eq!(parse_amount("1,298,000원"), Some(1_298_000));
        assert_eq!(parse_amount("₩1,298,000"), Some(1_298_000));
        assert_eq!(parse_amount("만"), None);
        assert_eq!(parse_amount("1만 2억"), None);
        assert_eq!(parse_amount("견적서"), None);
        assert_eq!(parse_amount("3월"), None);
        assert_eq!(parse_amount("1.2345"), None);
    }

    #[test]
    fn vat_split_matches_hometax_example() {
        assert_eq!(res("1298000 부가세"), vec!["1,180,000", "118,000", "1,298,000"]);
        assert_eq!(res("1,298,000 vat"), vec!["1,180,000", "118,000", "1,298,000"]);
        assert_eq!(res("1,298,000 VAT"), vec!["1,180,000", "118,000", "1,298,000"]);
        assert_eq!(res("부가세 1298000"), vec!["1,180,000", "118,000", "1,298,000"]);
        assert_eq!(res("1억2천 부가세"), vec!["109,090,910", "10,909,090", "120,000,000"]);
        // 10,000 → 9,091 + 909 (세액 = 10,000 ÷ 11 절사)
        assert_eq!(res("10000 부가세"), vec!["9,091", "909", "10,000"]);
    }

    #[test]
    fn split_always_adds_up_and_tax_matches_gross_up() {
        for total in 1..200_000i128 {
            let (s, t) = split_vat(total);
            assert_eq!(s + t, total);
            assert!(t * 11 <= total && total - t * 11 < 11, "total {total}");
        }
        for supply in 1..100_000i128 {
            let (_, total) = gross_up_vat(supply);
            // Splitting a grossed-up total returns the same 공급가액.
            assert_eq!(split_vat(total).0, supply, "supply {supply}");
        }
    }

    #[test]
    fn vat_gross_up() {
        assert_eq!(res("공급가 1180000"), vec!["1,298,000", "118,000", "1,180,000"]);
        assert_eq!(res("공급가액 1,180,000"), vec!["1,298,000", "118,000", "1,180,000"]);
        assert_eq!(res("1180000 +부가세"), vec!["1,298,000", "118,000", "1,180,000"]);
        assert_eq!(res("1180000 + vat"), vec!["1,298,000", "118,000", "1,180,000"]);
        assert_eq!(res("1180000 부가세 별도"), vec!["1,298,000", "118,000", "1,180,000"]);
        assert_eq!(res("12345 +부가세"), vec!["13,579", "1,234", "12,345"]);
    }

    #[test]
    fn amount_in_words() {
        let r = res("1298000 한글");
        assert_eq!(r[0], "일금 일백이십구만팔천원정");
        assert_eq!(r[1], "금 일백이십구만팔천원정 (₩1,298,000)");
        assert_eq!(r[2], "金 壹佰貳拾玖萬捌仟圓整");
        assert_eq!(res("한글 15000000")[0], "일금 일천오백만원정");
        assert_eq!(res("1억2천 한글로")[0], "일금 일억이천만원정");
        assert_eq!(res("10001 한글")[0], "일금 일만일원정");
        assert_eq!(res("1100 한글")[0], "일금 일천일백원정");
        assert_eq!(res("100000000 한자")[2], "金 壹億圓整");
    }

    #[test]
    fn unit_arithmetic_and_plain_units() {
        assert_eq!(res("1억2천 + 500만"), vec!["125,000,000"]);
        assert_eq!(res("1,500만원 * 3"), vec!["45,000,000"]);
        assert_eq!(res("(3억 5천만 - 1억) / 2"), vec!["125,000,000"]);
        assert_eq!(res("12만5천"), vec!["125,000"]);
        assert_eq!(evaluate("12만5천")[0].0, "12만5천 (12만 5,000원)");
        assert_eq!(res("1억2천")[0], "120,000,000");
    }

    #[test]
    fn leaves_other_queries_alone() {
        for q in ["1+1", "2025", "견적서", "2025 견적서", "부가세", "vat", "한글", "3월 정산", "n 견적서", "1억 견적서", "12/30", ""] {
            assert!(evaluate(q).is_empty(), "{q}");
        }
    }

    #[test]
    fn shows_up_as_calculator_rows_in_instant_search() {
        use crate::models::{InstantItem, InstantSearchRequest};
        let db = crate::db::Database::open_in_memory().unwrap();
        let run = |q: &str| -> Vec<(String, String)> {
            let req: InstantSearchRequest =
                serde_json::from_str(&format!("{{\"query\":{:?}}}", q)).unwrap();
            crate::search::instant::instant_search(&db, &req)
                .unwrap()
                .items
                .into_iter()
                .filter_map(|i| match i {
                    InstantItem::Calculator { expression, result, .. } => Some((expression, result)),
                    _ => None,
                })
                .collect()
        };
        let rows = run("1298000 부가세");
        assert_eq!(
            rows.iter().map(|r| r.1.as_str()).collect::<Vec<_>>(),
            vec!["1,180,000", "118,000", "1,298,000"]
        );
        assert!(rows[0].0.starts_with("공급가액"));
        assert_eq!(run("1+1"), vec![("1+1".to_string(), "2".to_string())]);
        assert_eq!(run("1298000 한글")[0].1, "일금 일백이십구만팔천원정");
        assert!(run("견적서").is_empty());
        // Upstream extension filters (0.1.5) show documents only, so money rows hide too.
        assert!(run("1298000 부가세 .pdf").is_empty());
        assert!(run("ext:xlsx 1298000 한글").is_empty());
    }
}
