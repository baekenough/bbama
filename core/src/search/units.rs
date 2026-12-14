//! Unit conversion rows for the launcher calculator (`1200mm`, `32인치`, `30평`, `1200x600x750mm`,
//! `1200mm to inch`, `30평 제곱미터로`). Shown as 「단위 변환」 rows (`InstantItem::Tool`): Enter copies the result.
//!
//! Only a number followed by a known unit (optionally a dimension list and an explicit target) is handled,
//! so plain numbers, amounts (`3천`, `1억2천`), dates (`12/30`) and VAT queries are left to their own modules.

/// (expression, result) — same shape as `money::MoneyRow`.
pub type UnitRow = (String, String);

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Dim {
    Length,
    Area,
    Weight,
    Volume,
    Temperature,
    Speed,
}

#[derive(Clone, Copy, Debug)]
struct Unit {
    /// Symbol shown in results.
    symbol: &'static str,
    /// Korean name shown in the expression ("→ 인치").
    name: &'static str,
    dim: Dim,
    /// Value of one unit in the dimension's base unit (m, ㎡, kg, L, km/h). Unused for temperature.
    factor: f64,
    /// Decimal places in results.
    decimals: usize,
    /// Default targets when the query has none.
    defaults: &'static [&'static str],
    /// Words that mean this unit (matched case-insensitively for ASCII).
    aliases: &'static [&'static str],
}

const PYEONG_M2: f64 = 400.0 / 121.0; // 1평 = 400/121 ㎡ ≈ 3.3058 ㎡ (계량법 환산 기준)

const UNITS: &[Unit] = &[
    Unit { symbol: "mm", name: "밀리미터", dim: Dim::Length, factor: 0.001, decimals: 0, defaults: &["cm", "in"], aliases: &["mm", "밀리미터", "밀리"] },
    Unit { symbol: "cm", name: "센티미터", dim: Dim::Length, factor: 0.01, decimals: 1, defaults: &["in"], aliases: &["cm", "센티미터", "센티", "센치"] },
    Unit { symbol: "m", name: "미터", dim: Dim::Length, factor: 1.0, decimals: 2, defaults: &["ft", "in"], aliases: &["m", "미터"] },
    Unit { symbol: "km", name: "킬로미터", dim: Dim::Length, factor: 1000.0, decimals: 2, defaults: &["mi"], aliases: &["km", "킬로미터"] },
    Unit { symbol: "in", name: "인치", dim: Dim::Length, factor: 0.0254, decimals: 1, defaults: &["cm", "mm"], aliases: &["in", "inch", "inches", "인치", "\"", "″"] },
    Unit { symbol: "ft", name: "피트", dim: Dim::Length, factor: 0.3048, decimals: 2, defaults: &["cm", "m"], aliases: &["ft", "feet", "foot", "피트", "'", "′"] },
    Unit { symbol: "yd", name: "야드", dim: Dim::Length, factor: 0.9144, decimals: 2, defaults: &["m"], aliases: &["yd", "yard", "yards", "야드"] },
    Unit { symbol: "mi", name: "마일", dim: Dim::Length, factor: 1609.344, decimals: 2, defaults: &["km"], aliases: &["mi", "mile", "miles", "마일"] },
    Unit { symbol: "㎡", name: "제곱미터", dim: Dim::Area, factor: 1.0, decimals: 2, defaults: &["평", "ft²"], aliases: &["㎡", "m2", "m²", "제곱미터", "sqm", "평방미터"] },
    Unit { symbol: "평", name: "평", dim: Dim::Area, factor: PYEONG_M2, decimals: 2, defaults: &["㎡"], aliases: &["평"] },
    Unit { symbol: "ft²", name: "제곱피트", dim: Dim::Area, factor: 0.09290304, decimals: 1, defaults: &["㎡", "평"], aliases: &["ft²", "ft2", "sqft", "sq ft", "제곱피트"] },
    Unit { symbol: "g", name: "그램", dim: Dim::Weight, factor: 0.001, decimals: 1, defaults: &["oz"], aliases: &["g", "그램"] },
    Unit { symbol: "kg", name: "킬로그램", dim: Dim::Weight, factor: 1.0, decimals: 2, defaults: &["lb"], aliases: &["kg", "킬로그램", "킬로"] },
    Unit { symbol: "lb", name: "파운드", dim: Dim::Weight, factor: 0.45359237, decimals: 2, defaults: &["kg"], aliases: &["lb", "lbs", "파운드"] },
    Unit { symbol: "oz", name: "온스", dim: Dim::Weight, factor: 0.028349523125, decimals: 2, defaults: &["g"], aliases: &["oz", "온스"] },
    Unit { symbol: "mL", name: "밀리리터", dim: Dim::Volume, factor: 0.001, decimals: 0, defaults: &["L"], aliases: &["ml", "밀리리터"] },
    Unit { symbol: "L", name: "리터", dim: Dim::Volume, factor: 1.0, decimals: 2, defaults: &["gal"], aliases: &["l", "리터"] },
    Unit { symbol: "gal", name: "갤런(미국)", dim: Dim::Volume, factor: 3.785411784, decimals: 2, defaults: &["L"], aliases: &["gal", "gallon", "gallons", "갤런"] },
    Unit { symbol: "°C", name: "섭씨", dim: Dim::Temperature, factor: 1.0, decimals: 1, defaults: &["°F"], aliases: &["°c", "℃", "도씨", "섭씨"] },
    Unit { symbol: "°F", name: "화씨", dim: Dim::Temperature, factor: 1.0, decimals: 1, defaults: &["°C"], aliases: &["°f", "℉", "화씨"] },
    Unit { symbol: "km/h", name: "시속(km)", dim: Dim::Speed, factor: 1.0, decimals: 1, defaults: &["mph"], aliases: &["km/h", "kph", "킬로미터/시"] },
    Unit { symbol: "mph", name: "마일/시", dim: Dim::Speed, factor: 1.609344, decimals: 1, defaults: &["km/h"], aliases: &["mph"] },
];

fn unit_by_symbol(symbol: &str) -> Option<&'static Unit> {
    UNITS.iter().find(|u| u.symbol == symbol)
}

/// Exact alias match (ASCII case-insensitive).
fn lookup(word: &str) -> Option<&'static Unit> {
    let w = word.trim();
    if w.is_empty() {
        return None;
    }
    let lower = w.to_lowercase();
    UNITS.iter().find(|u| u.aliases.iter().any(|a| *a == lower || *a == w))
}

/// Target word after `to`/`in`/`→`, with Korean particles removed (`인치로`, `제곱미터으로`, `평으로`).
fn lookup_target(word: &str) -> Option<&'static Unit> {
    let w = word.trim();
    if let Some(u) = lookup(w) {
        return Some(u);
    }
    for suffix in ["으로", "로", "는", "은", "?"] {
        if let Some(stem) = w.strip_suffix(suffix) {
            if let Some(u) = lookup(stem) {
                return Some(u);
            }
        }
    }
    None
}

pub fn evaluate(input: &str) -> Vec<UnitRow> {
    let q = input.trim();
    if q.is_empty() || q.chars().count() > 60 || !q.starts_with(|c: char| c.is_ascii_digit() || c == '-' || c == '.') {
        return Vec::new();
    }
    let (source, target) = split_target(q);
    let Some((values, unit)) = parse_quantity(source) else {
        return Vec::new();
    };
    let targets: Vec<&'static Unit> = match target {
        Some(t) => {
            if t.dim != unit.dim || t.symbol == unit.symbol {
                return Vec::new();
            }
            vec![t]
        }
        None => unit.defaults.iter().filter_map(|s| unit_by_symbol(s)).collect(),
    };
    if values.len() > 1 && unit.dim != Dim::Length {
        return Vec::new(); // dimension lists only make sense for lengths
    }
    let source_text = format!("{} {}", values.iter().map(|v| fmt(*v, None)).collect::<Vec<_>>().join(" × "), unit.symbol);
    targets
        .into_iter()
        .map(|t| {
            let converted: Vec<String> = values.iter().map(|v| fmt(convert(*v, unit, t), Some(t.decimals))).collect();
            let result = if t.symbol == "평" {
                format!("{}평", converted.join(" × "))
            } else {
                format!("{} {}", converted.join(" × "), t.symbol)
            };
            (format!("{source_text} → {}", t.name), result)
        })
        .collect()
}

/// Splits `1200mm to inch` / `1200mm in cm` / `1200mm → in` / `1200mm 인치로` into source and target unit.
fn split_target(q: &str) -> (&str, Option<&'static Unit>) {
    for sep in [" to ", " in ", " → ", "→", " -> ", "->", " = ", "="] {
        if let Some(idx) = q.to_lowercase().find(sep) {
            // `to_lowercase` keeps byte offsets for these ASCII separators and Hangul/ASCII text.
            if q.is_char_boundary(idx) && q.is_char_boundary(idx + sep.len()) {
                let (src, tgt) = (&q[..idx], &q[idx + sep.len()..]);
                if let Some(t) = lookup_target(tgt) {
                    return (src.trim(), Some(t));
                }
            }
        }
    }
    // Korean: last word ends with 로/으로 (`1200mm 인치로`, `30평을 제곱미터로`).
    if let Some((src, last)) = q.rsplit_once(char::is_whitespace) {
        if last.ends_with('로') {
            if let Some(t) = lookup_target(last) {
                let src = src.trim();
                let src = src.strip_suffix('을').or_else(|| src.strip_suffix('를')).unwrap_or(src);
                return (src.trim(), Some(t));
            }
        }
    }
    (q, None)
}

/// `1,200mm`, `32 인치`, `5.5'`, `1200x600x750mm`, `1200 × 600 mm`, `-10°C`.
fn parse_quantity(s: &str) -> Option<(Vec<f64>, &'static Unit)> {
    let s = s.trim();
    // The longest alias the text ends with is the unit (`m2` before `2`, `km/h` before `h`).
    let lower = s.to_lowercase();
    let mut best: Option<(&'static Unit, usize)> = None;
    for u in UNITS {
        for alias in u.aliases {
            if lower.ends_with(alias) && best.map_or(true, |(_, l)| alias.len() > l) {
                best = Some((u, alias.len()));
            }
        }
    }
    let (unit, alias_len) = best?;
    let unit_start = lower.len() - alias_len;
    if !s.is_char_boundary(unit_start) || lower.len() != s.len() {
        return None;
    }
    let numbers = s[..unit_start].trim();
    let parts: Vec<&str> = numbers.split(['x', 'X', '×', '*']).map(str::trim).collect();
    if parts.is_empty() || parts.len() > 3 {
        return None;
    }
    let mut values = Vec::with_capacity(parts.len());
    for p in parts {
        values.push(parse_number(p, unit.dim == Dim::Temperature && values.is_empty())?);
    }
    Some((values, unit))
}

fn parse_number(p: &str, allow_negative: bool) -> Option<f64> {
    let (neg, body) = match p.strip_prefix('-') {
        Some(rest) if allow_negative => (true, rest),
        Some(_) => return None,
        None => (false, p),
    };
    if body.is_empty() || !body.chars().all(|c| c.is_ascii_digit() || c == '.' || c == ',') {
        return None;
    }
    if !body.starts_with(|c: char| c.is_ascii_digit()) || body.matches('.').count() > 1 {
        return None;
    }
    // Commas only as thousands separators (`1,200`), never `1,2`.
    if body.contains(',') {
        let int_part = body.split('.').next()?;
        let groups: Vec<&str> = int_part.split(',').collect();
        if groups[0].is_empty() || groups[0].len() > 3 || groups[1..].iter().any(|g| g.len() != 3) {
            return None;
        }
    }
    let v: f64 = body.replace(',', "").parse().ok()?;
    if !v.is_finite() || v > 1e12 {
        return None;
    }
    Some(if neg { -v } else { v })
}

fn convert(v: f64, from: &Unit, to: &Unit) -> f64 {
    if from.dim == Dim::Temperature {
        return match (from.symbol, to.symbol) {
            ("°C", "°F") => v * 9.0 / 5.0 + 32.0,
            ("°F", "°C") => (v - 32.0) * 5.0 / 9.0,
            _ => v,
        };
    }
    v * from.factor / to.factor
}

/// Rounds to `decimals` (None = as typed, up to 3), trims trailing zeros and groups thousands.
fn fmt(v: f64, decimals: Option<usize>) -> String {
    let d = decimals.unwrap_or(3);
    let mut s = format!("{:.*}", d, v);
    if s.contains('.') {
        while s.ends_with('0') {
            s.pop();
        }
        if s.ends_with('.') {
            s.pop();
        }
    }
    if s == "-0" {
        s = "0".into();
    }
    let (sign, rest) = match s.strip_prefix('-') {
        Some(r) => ("-", r.to_string()),
        None => ("", s.clone()),
    };
    let (int_part, frac) = match rest.split_once('.') {
        Some((i, f)) => (i.to_string(), format!(".{f}")),
        None => (rest.clone(), String::new()),
    };
    let mut grouped = String::new();
    for (i, ch) in int_part.chars().enumerate() {
        if i > 0 && (int_part.len() - i) % 3 == 0 {
            grouped.push(',');
        }
        grouped.push(ch);
    }
    format!("{sign}{grouped}{frac}")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn res(q: &str) -> Vec<String> {
        evaluate(q).into_iter().map(|r| r.1).collect()
    }

    #[test]
    fn furniture_lengths() {
        assert_eq!(res("1200mm"), vec!["120 cm", "47.2 in"]);
        assert_eq!(res("1,200 mm"), vec!["120 cm", "47.2 in"]);
        assert_eq!(res("32인치"), vec!["81.3 cm", "813 mm"]);
        assert_eq!(res("32\""), vec!["81.3 cm", "813 mm"]);
        assert_eq!(res("75cm"), vec!["29.5 in"]);
        assert_eq!(res("6ft"), vec!["182.9 cm", "1.83 m"]);
        assert_eq!(res("2.4m"), vec!["7.87 ft", "94.5 in"]);
        assert_eq!(res("10km"), vec!["6.21 mi"]);
        assert_eq!(evaluate("1200mm")[1].0, "1,200 mm → 인치");
    }

    #[test]
    fn dimensions() {
        assert_eq!(res("1200x600x750mm"), vec!["120 × 60 × 75 cm", "47.2 × 23.6 × 29.5 in"]);
        assert_eq!(res("1200 × 600 mm"), vec!["120 × 60 cm", "47.2 × 23.6 in"]);
        assert_eq!(res("48x24 in"), vec!["121.9 × 61 cm", "1,219 × 610 mm"]);
        assert_eq!(evaluate("1200x600x750mm")[0].0, "1,200 × 600 × 750 mm → 센티미터");
        assert!(res("3x4평").is_empty(), "dimension lists are lengths only");
        assert!(res("1x2x3x4mm").is_empty());
    }

    #[test]
    fn area_pyeong() {
        assert_eq!(res("30평"), vec!["99.17 ㎡"]);
        assert_eq!(res("100㎡"), vec!["30.25평", "1,076.4 ft²"]);
        assert_eq!(res("100m2"), vec!["30.25평", "1,076.4 ft²"]);
        assert_eq!(res("84 제곱미터"), vec!["25.41평", "904.2 ft²"]);
        assert_eq!(res("1000 sqft"), vec!["92.9 ㎡", "28.1평"]);
        assert_eq!(res("1000 sqft")[1], "28.1평");
    }

    #[test]
    fn weight_volume_temperature_speed() {
        assert_eq!(res("10kg"), vec!["22.05 lb"]);
        assert_eq!(res("5 lbs"), vec!["2.27 kg"]);
        assert_eq!(res("500g"), vec!["17.64 oz"]);
        assert_eq!(res("16oz"), vec!["453.6 g"]);
        assert_eq!(res("2L"), vec!["0.53 gal"]);
        assert_eq!(res("500ml"), vec!["0.5 L"]);
        assert_eq!(res("1 gal"), vec!["3.79 L"]);
        assert_eq!(res("25°C"), vec!["77 °F"]);
        assert_eq!(res("-40℃"), vec!["-40 °F"]);
        assert_eq!(res("100°F"), vec!["37.8 °C"]);
        assert_eq!(res("100 km/h"), vec!["62.1 mph"]);
        assert_eq!(res("60mph"), vec!["96.6 km/h"]);
    }

    #[test]
    fn explicit_targets() {
        assert_eq!(res("1200mm to inch"), vec!["47.2 in"]);
        assert_eq!(res("1200mm in cm"), vec!["120 cm"]);
        assert_eq!(res("1200mm → ft"), vec!["3.94 ft"]);
        assert_eq!(res("1200mm 인치로"), vec!["47.2 in"]);
        assert_eq!(res("30평을 제곱미터로"), vec!["99.17 ㎡"]);
        assert_eq!(res("100㎡ 평으로"), vec!["30.25평"]);
        assert_eq!(res("2m to mm"), vec!["2,000 mm"]);
        assert_eq!(evaluate("1200mm to inch")[0].0, "1,200 mm → 인치");
        assert!(res("1200mm to kg").is_empty(), "different dimension");
        assert!(res("1200mm to mm").is_empty());
    }

    #[test]
    fn leaves_other_queries_alone() {
        for q in [
            "1+1", "2025", "1200", "1,298,000", "견적서", "3천", "1억2천", "1억2천+3500만", "12/30", "오늘+45일",
            "1298000 부가세", "100 eur", "$250", "1000엔", "5만원 usd", "2025 견적서", "30평 아파트 견적", "mm",
            "1200mm 견적서", "-5mm", "1,2mm", "1..2mm", "n 30평", "택배 1234", "", "1200 x", "x600mm", "3분", "10시",
        ] {
            assert!(evaluate(q).is_empty(), "{q} -> {:?}", evaluate(q));
        }
    }

    #[test]
    fn shows_up_as_unit_rows_in_instant_search() {
        use crate::models::{InstantItem, InstantSearchRequest};
        let db = crate::db::Database::open_in_memory().unwrap();
        let run = |q: &str| -> Vec<String> {
            let req: InstantSearchRequest = serde_json::from_str(&format!("{{\"query\":{:?}}}", q)).unwrap();
            crate::search::instant::instant_search(&db, &req)
                .unwrap()
                .items
                .into_iter()
                .filter_map(|i| match i {
                    InstantItem::Calculator { result, .. } => Some(result),
                    InstantItem::Tool { tool, result, .. } if tool == "unit_convert" => Some(format!("unit:{result}")),
                    _ => None,
                })
                .collect()
        };
        assert_eq!(run("1200mm"), vec!["unit:120 cm", "unit:47.2 in"]);
        assert_eq!(run("30평"), vec!["unit:99.17 ㎡"]);
        // Other calculator modules keep their own rows and are not joined by unit rows.
        assert_eq!(run("1+1"), vec!["2"]);
        assert_eq!(run("3천"), crate::search::money::evaluate("3천").into_iter().map(|r| r.1).collect::<Vec<_>>());
        assert_eq!(run("1298000 부가세").len(), 3);
        // Extension filters show documents only.
        assert!(run("1200mm .pdf").is_empty());
    }

    #[test]
    fn unit_rows_serialize_as_tool_rows() {
        let row = crate::models::InstantItem::Tool {
            tool: "unit_convert".into(),
            expression: "1200 mm → 센티미터".into(),
            result: "120 cm".into(),
            score: 1998.0,
        };
        let json: serde_json::Value = serde_json::to_value(&row).unwrap();
        assert_eq!(json["kind"], "tool");
        assert_eq!(json["tool"], "unit_convert");
        assert_eq!(json["result"], "120 cm");
    }

    #[test]
    fn number_formatting() {
        assert_eq!(fmt(1219.2, Some(0)), "1,219");
        assert_eq!(fmt(0.5, Some(2)), "0.5");
        assert_eq!(fmt(-0.01, Some(1)), "0");
        assert_eq!(fmt(1234567.891, Some(2)), "1,234,567.89");
    }
}
