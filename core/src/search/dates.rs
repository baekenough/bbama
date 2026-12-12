//! Date calculator for the launcher.
//!
//! - `오늘+45일`, `오늘-3주`, `내일+2개월`, `2026-12-11+100일`, `45일 뒤`, `3주 전`
//! - business days: `+10영업일`, `오늘+10영업일`, `10영업일 후`, `영업일 10일 뒤`, `12/30부터 5영업일`
//!   (skips Saturdays, Sundays and Korean public holidays, see [`HOLIDAYS`])
//! - D-day: `12/30까지`, `D-day 12/30`, `디데이 2027-01-05`, `12월 30일까지` → `D-19`
//! - span: `12/11~2027-01-05`, `12/11부터 1/5까지` → days between
//!
//! Dates: `YYYY-MM-DD`, `YYYY.MM.DD`, `YYYY/MM/DD`, `MM/DD`, `M.D`, `YYYY년 M월 D일`, `M월 D일`.
//! A date without a year is this year; for D-day/까지 a date already past this year means next year.
//! Everything is computed on plain calendar dates; "today" comes from the local time zone and is
//! injectable for tests ([`evaluate_on`]).

/// One result row: (expression shown as `= …`, result copied on Enter).
pub type DateRow = (String, String);

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub struct Date {
    pub y: i64,
    pub m: i64,
    pub d: i64,
}

/// Korean public holidays for 2025–2028: 공휴일에 관한 법률(2026년 개정으로 노동절·제헌절 공휴일 지정)과
/// 대체공휴일 규정을 반영한 날짜표. 설날·추석 연휴, 부처님오신날 같은 음력 공휴일, 선거일(2025 대선,
/// 2026 지방선거, 2028 총선), 2025-01-27 임시공휴일을 포함하며 python `holidays` 0.110의 KR 달력과
/// 날짜 단위로 일치하는 것을 확인했습니다. 나중에 지정되는 임시공휴일은 들어 있지 않고, 이 범위 밖의
/// 날짜는 주말만 건너뜁니다(결과에 표시).
pub const HOLIDAYS: &[(i64, i64, i64, &str)] = &[
    (2025, 1, 1, "신정"),
    (2025, 1, 27, "임시공휴일"),
    (2025, 1, 28, "설날 전날"),
    (2025, 1, 29, "설날"),
    (2025, 1, 30, "설날 다음날"),
    (2025, 3, 1, "삼일절"),
    (2025, 3, 3, "대체공휴일(삼일절)"),
    (2025, 5, 5, "부처님오신날·어린이날"),
    (2025, 5, 6, "대체공휴일(부처님오신날·어린이날)"),
    (2025, 6, 3, "대통령선거일"),
    (2025, 6, 6, "현충일"),
    (2025, 8, 15, "광복절"),
    (2025, 10, 3, "개천절"),
    (2025, 10, 5, "추석 전날"),
    (2025, 10, 6, "추석"),
    (2025, 10, 7, "추석 다음날"),
    (2025, 10, 8, "대체공휴일(추석)"),
    (2025, 10, 9, "한글날"),
    (2025, 12, 25, "성탄절"),
    (2026, 1, 1, "신정"),
    (2026, 2, 16, "설날 전날"),
    (2026, 2, 17, "설날"),
    (2026, 2, 18, "설날 다음날"),
    (2026, 3, 1, "삼일절"),
    (2026, 3, 2, "대체공휴일(삼일절)"),
    (2026, 5, 1, "노동절"),
    (2026, 5, 5, "어린이날"),
    (2026, 5, 24, "부처님오신날"),
    (2026, 5, 25, "대체공휴일(부처님오신날)"),
    (2026, 6, 3, "지방선거일"),
    (2026, 6, 6, "현충일"),
    (2026, 7, 17, "제헌절"),
    (2026, 8, 15, "광복절"),
    (2026, 8, 17, "대체공휴일(광복절)"),
    (2026, 9, 24, "추석 전날"),
    (2026, 9, 25, "추석"),
    (2026, 9, 26, "추석 다음날"),
    (2026, 10, 3, "개천절"),
    (2026, 10, 5, "대체공휴일(개천절)"),
    (2026, 10, 9, "한글날"),
    (2026, 12, 25, "성탄절"),
    (2027, 1, 1, "신정"),
    (2027, 2, 6, "설날 전날"),
    (2027, 2, 7, "설날"),
    (2027, 2, 8, "설날 다음날"),
    (2027, 2, 9, "대체공휴일(설날)"),
    (2027, 3, 1, "삼일절"),
    (2027, 5, 1, "노동절"),
    (2027, 5, 3, "대체공휴일(노동절)"),
    (2027, 5, 5, "어린이날"),
    (2027, 5, 13, "부처님오신날"),
    (2027, 6, 6, "현충일"),
    (2027, 7, 17, "제헌절"),
    (2027, 7, 19, "대체공휴일(제헌절)"),
    (2027, 8, 15, "광복절"),
    (2027, 8, 16, "대체공휴일(광복절)"),
    (2027, 9, 14, "추석 전날"),
    (2027, 9, 15, "추석"),
    (2027, 9, 16, "추석 다음날"),
    (2027, 10, 3, "개천절"),
    (2027, 10, 4, "대체공휴일(개천절)"),
    (2027, 10, 9, "한글날"),
    (2027, 10, 11, "대체공휴일(한글날)"),
    (2027, 12, 25, "성탄절"),
    (2027, 12, 27, "대체공휴일(성탄절)"),
    (2028, 1, 1, "신정"),
    (2028, 1, 26, "설날 전날"),
    (2028, 1, 27, "설날"),
    (2028, 1, 28, "설날 다음날"),
    (2028, 3, 1, "삼일절"),
    (2028, 4, 12, "국회의원선거일"),
    (2028, 5, 1, "노동절"),
    (2028, 5, 2, "부처님오신날"),
    (2028, 5, 5, "어린이날"),
    (2028, 6, 6, "현충일"),
    (2028, 7, 17, "제헌절"),
    (2028, 8, 15, "광복절"),
    (2028, 10, 2, "추석 전날"),
    (2028, 10, 3, "개천절·추석"),
    (2028, 10, 4, "추석 다음날"),
    (2028, 10, 5, "대체공휴일(추석)"),
    (2028, 10, 9, "한글날"),
    (2028, 12, 25, "성탄절"),
];
const HOLIDAY_FIRST_YEAR: i64 = 2025;
const HOLIDAY_LAST_YEAR: i64 = 2028;

// ---------------------------------------------------------------------------------------------
// Calendar arithmetic (proleptic Gregorian, days since 1970-01-01)

impl Date {
    pub fn new(y: i64, m: i64, d: i64) -> Option<Date> {
        if !(1..=12).contains(&m) || d < 1 || d > days_in_month(y, m) || !(1900..=2999).contains(&y) {
            return None;
        }
        Some(Date { y, m, d })
    }

    fn days(self) -> i64 {
        let y = if self.m <= 2 { self.y - 1 } else { self.y };
        let era = y.div_euclid(400);
        let yoe = y - era * 400;
        let mp = (self.m + 9) % 12;
        let doy = (153 * mp + 2) / 5 + self.d - 1;
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
        era * 146097 + doe - 719468
    }

    fn from_days(z: i64) -> Date {
        let z = z + 719468;
        let era = z.div_euclid(146097);
        let doe = z - era * 146097;
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
        let mp = (5 * doy + 2) / 153;
        let d = doy - (153 * mp + 2) / 5 + 1;
        let m = if mp < 10 { mp + 3 } else { mp - 9 };
        let y = yoe + era * 400 + if m <= 2 { 1 } else { 0 };
        Date { y, m, d }
    }

    fn add_days(self, n: i64) -> Date {
        Date::from_days(self.days() + n)
    }

    fn add_months(self, n: i64) -> Option<Date> {
        let idx = self.y * 12 + (self.m - 1) + n;
        let (y, m) = (idx.div_euclid(12), idx.rem_euclid(12) + 1);
        Date::new(y, m, self.d.min(days_in_month(y, m)))
    }

    /// 0 = Sunday … 6 = Saturday
    fn weekday(self) -> i64 {
        (self.days() + 4).rem_euclid(7)
    }

    fn is_weekend(self) -> bool {
        matches!(self.weekday(), 0 | 6)
    }

    fn holiday(self) -> Option<&'static str> {
        HOLIDAYS
            .iter()
            .find(|h| h.0 == self.y && h.1 == self.m && h.2 == self.d)
            .map(|h| h.3)
    }

    fn is_business_day(self) -> bool {
        !self.is_weekend() && self.holiday().is_none()
    }

    fn label(self) -> String {
        const WD: [&str; 7] = ["일", "월", "화", "수", "목", "금", "토"];
        let mut s = format!("{:04}-{:02}-{:02} ({})", self.y, self.m, self.d, WD[self.weekday() as usize]);
        if let Some(h) = self.holiday() {
            s.push_str(&format!(" {}", h));
        }
        s
    }
}

fn days_in_month(y: i64, m: i64) -> i64 {
    match m {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 if (y % 4 == 0 && y % 100 != 0) || y % 400 == 0 => 29,
        2 => 28,
        _ => 0,
    }
}

fn outside_holiday_table(a: Date, b: Date) -> bool {
    let (lo, hi) = if a <= b { (a, b) } else { (b, a) };
    lo.y < HOLIDAY_FIRST_YEAR || hi.y > HOLIDAY_LAST_YEAR
}

/// Move `n` business days from `start` (not counting `start` itself); negative goes backwards.
fn add_business_days(start: Date, n: i64) -> Date {
    let step = if n < 0 { -1 } else { 1 };
    let mut left = n.abs();
    let mut d = start;
    while left > 0 {
        d = d.add_days(step);
        if d.is_business_day() {
            left -= 1;
        }
    }
    d
}

/// Business days in (from, to].
fn business_days_between(from: Date, to: Date) -> i64 {
    let (lo, hi, sign) = if from <= to { (from, to, 1) } else { (to, from, -1) };
    let mut n = 0;
    let mut d = lo;
    while d < hi {
        d = d.add_days(1);
        if d.is_business_day() {
            n += 1;
        }
    }
    n * sign
}

// ---------------------------------------------------------------------------------------------
// Today (local time zone)

#[repr(C)]
struct Tm {
    tm_sec: i32,
    tm_min: i32,
    tm_hour: i32,
    tm_mday: i32,
    tm_mon: i32,
    tm_year: i32,
    tm_wday: i32,
    tm_yday: i32,
    tm_isdst: i32,
    tm_gmtoff: std::os::raw::c_long,
    tm_zone: *const std::os::raw::c_char,
}

unsafe extern "C" {
    fn time(t: *mut i64) -> i64;
    fn localtime_r(t: *const i64, out: *mut Tm) -> *mut Tm;
}

/// Today's date in the Mac's local time zone.
pub fn local_today() -> Option<Date> {
    let mut tm = Tm {
        tm_sec: 0,
        tm_min: 0,
        tm_hour: 0,
        tm_mday: 0,
        tm_mon: 0,
        tm_year: 0,
        tm_wday: 0,
        tm_yday: 0,
        tm_isdst: 0,
        tm_gmtoff: 0,
        tm_zone: std::ptr::null(),
    };
    // SAFETY: plain libc calls with valid pointers to stack values.
    let ok = unsafe {
        let now = time(std::ptr::null_mut());
        !localtime_r(&now, &mut tm).is_null()
    };
    if !ok {
        return None;
    }
    Date::new(tm.tm_year as i64 + 1900, tm.tm_mon as i64 + 1, tm.tm_mday as i64)
}

/// Entry point used by instant search.
pub fn evaluate(input: &str) -> Vec<DateRow> {
    match local_today() {
        Some(today) => evaluate_on(input, today),
        None => Vec::new(),
    }
}

// ---------------------------------------------------------------------------------------------
// Parsing

struct Cur<'a> {
    s: &'a str,
    i: usize,
}

impl<'a> Cur<'a> {
    fn rest(&self) -> &'a str {
        &self.s[self.i..]
    }
    fn ws(&mut self) {
        while let Some(c) = self.rest().chars().next() {
            if c.is_whitespace() {
                self.i += c.len_utf8();
            } else {
                break;
            }
        }
    }
    fn eat(&mut self, w: &str) -> bool {
        if self.rest().starts_with(w) {
            self.i += w.len();
            true
        } else {
            false
        }
    }
    fn eat_any(&mut self, ws: &[&str]) -> Option<usize> {
        ws.iter().position(|w| self.eat(w))
    }
    fn num(&mut self) -> Option<i64> {
        let r = self.rest();
        let len = r.bytes().take_while(|b| b.is_ascii_digit()).count();
        if len == 0 || len > 6 {
            return None;
        }
        self.i += len;
        r[..len].parse().ok()
    }
    fn done(&mut self) -> bool {
        self.ws();
        self.i >= self.s.len()
    }
}

/// A date as typed; `year_given` is false for `MM/DD` and `M월 D일`.
#[derive(Clone, Copy)]
struct Typed {
    y: Option<i64>,
    m: i64,
    d: i64,
}

fn parse_date(c: &mut Cur) -> Option<Typed> {
    let save = c.i;
    let r = (|| {
        let n1 = c.num()?;
        // Korean: [YYYY년] M월 D일
        if c.rest().starts_with('년') || c.rest().starts_with('월') {
            let mut y = None;
            let mut m = n1;
            if c.eat("년") {
                y = Some(n1);
                c.ws();
                m = c.num()?;
            }
            if !c.eat("월") {
                return None;
            }
            c.ws();
            let d = c.num()?;
            if !c.eat("일") {
                return None;
            }
            return Some(Typed { y, m, d });
        }
        let sep = c.rest().chars().next()?;
        if !matches!(sep, '-' | '.' | '/') {
            return None;
        }
        c.i += 1;
        let n2 = c.num()?;
        let save2 = c.i;
        if c.eat(&sep.to_string()) {
            if let Some(n3) = c.num() {
                if n1 >= 1000 {
                    return Some(Typed { y: Some(n1), m: n2, d: n3 });
                }
                return None;
            }
            c.i = save2;
        }
        if sep == '-' || n1 >= 1000 {
            return None; // `12-30` is subtraction territory; `2026/12` is not a day
        }
        Some(Typed { y: None, m: n1, d: n2 })
    })();
    if r.is_none() {
        c.i = save;
    }
    r
}

fn resolve(t: Typed, today: Date, roll_forward: bool) -> Option<Date> {
    match t.y {
        Some(y) => Date::new(y, t.m, t.d),
        None => {
            let d = Date::new(today.y, t.m, t.d)?;
            if roll_forward && d < today { Date::new(today.y + 1, t.m, t.d) } else { Some(d) }
        }
    }
}

#[derive(Clone, Copy, PartialEq)]
enum Unit {
    Day,
    Week,
    Month,
    Year,
    BusinessDay,
}

/// Evaluate with an explicit "today" (tests).
pub fn evaluate_on(input: &str, today: Date) -> Vec<DateRow> {
    let q = input.trim().to_lowercase();
    if q.is_empty() || q.chars().count() > 60 || !q.chars().any(|c| c.is_ascii_digit()) {
        return Vec::new();
    }
    d_day(&q, today)
        .or_else(|| span(&q, today))
        .or_else(|| arithmetic(&q, today))
        .unwrap_or_default()
}

fn d_day(q: &str, today: Date) -> Option<Vec<DateRow>> {
    let mut c = Cur { s: q, i: 0 };
    let prefixed = c.eat_any(&["d-day", "dday", "디데이", "d day"]).is_some();
    c.ws();
    let t = parse_date(&mut c)?;
    c.ws();
    let suffixed = c.eat_any(&["까지", "d-day", "디데이"]).is_some();
    if !(prefixed ^ suffixed) || !c.done() {
        return None;
    }
    let target = resolve(t, today, true)?;
    let diff = target.days() - today.days();
    let dday = match diff {
        0 => "D-DAY".to_string(),
        n if n > 0 => format!("D-{}", n),
        n => format!("D+{}", -n),
    };
    let left = if diff >= 0 { format!("{}일 남음", diff) } else { format!("{}일 지남", -diff) };
    let mut rows = vec![(format!("{}까지 · {}", target.label(), left), dday)];
    let bd = business_days_between(today, target);
    let mut note = format!("영업일 기준 (오늘 {} 제외, 주말·공휴일 제외)", today.label());
    if outside_holiday_table(today, target) {
        note.push_str(" · 표 범위 밖이라 주말만 제외");
    }
    rows.push((note, format!("영업일 {}일", bd.abs())));
    Some(rows)
}

fn span(q: &str, today: Date) -> Option<Vec<DateRow>> {
    let mut c = Cur { s: q, i: 0 };
    let a = parse_date(&mut c)?;
    c.ws();
    c.eat_any(&["~", "부터", "에서"])?;
    c.ws();
    let b = parse_date(&mut c)?;
    c.ws();
    c.eat("까지");
    if !c.done() {
        return None;
    }
    let a = resolve(a, today, false)?;
    // Only infer the end year when the user omitted it. Use the start as the
    // reference so a range in another year can also cross New Year.
    let b = resolve(b, a, true)?;
    let n = b.days() - a.days();
    let mut expr = format!(
        "{} → {} · 양끝 포함 {}일 · 영업일 {}일",
        a.label(),
        b.label(),
        n.abs() + 1,
        business_days_between(a, b).abs()
    );
    if outside_holiday_table(a, b) {
        expr.push_str("(주말만 제외)");
    }
    Some(vec![(expr, format!("{}일", n.abs()))])
}

fn arithmetic(q: &str, today: Date) -> Option<Vec<DateRow>> {
    let mut c = Cur { s: q, i: 0 };
    // Base date
    let mut base_label: Option<String> = None;
    let mut base = today;
    const RELATIVE: &[(&str, i64)] = &[("오늘", 0), ("내일", 1), ("모레", 2), ("어제", -1), ("그제", -2), ("today", 0)];
    if let Some(idx) = c.eat_any(&RELATIVE.iter().map(|r| r.0).collect::<Vec<_>>()) {
        base = today.add_days(RELATIVE[idx].1);
        base_label = Some(format!("{}({})", RELATIVE[idx].0, base.label()));
    } else if let Some(t) = parse_date(&mut c) {
        base = resolve(t, today, false)?;
        base_label = Some(base.label());
    }
    c.ws();
    if base_label.is_some() {
        c.eat_any(&["부터", "기준", "에서"]);
    }

    let mut terms: Vec<(i64, Unit)> = Vec::new();
    let mut signed = false;
    loop {
        c.ws();
        if c.done() {
            break;
        }
        let save = c.i;
        let sign = match c.eat_any(&["+", "-", "−"]) {
            Some(0) => {
                signed = true;
                1
            }
            Some(_) => {
                signed = true;
                -1
            }
            None => 1,
        };
        c.ws();
        let biz_prefix = c.eat("영업일");
        c.ws();
        let Some(n) = c.num() else {
            c.i = save;
            break;
        };
        c.ws();
        let unit = match c.eat_any(&["영업일", "일", "주일", "주", "개월", "달", "년"]) {
            Some(0) => Unit::BusinessDay,
            Some(1) if biz_prefix => Unit::BusinessDay,
            Some(1) => Unit::Day,
            Some(2) | Some(3) if !biz_prefix => Unit::Week,
            Some(4) | Some(5) if !biz_prefix => Unit::Month,
            Some(6) if !biz_prefix => Unit::Year,
            _ => return None,
        };
        terms.push((sign * n, unit));
    }
    c.ws();
    let direction = c.eat_any(&["이후", "이전", "뒤", "후", "전", "까지"]);
    if !c.done() || terms.is_empty() {
        return None;
    }
    let negate = matches!(direction, Some(1) | Some(4));
    if direction.is_some() && signed {
        return None; // `+3일 전` is ambiguous
    }
    if base_label.is_none() && !signed && direction.is_none() {
        return None; // plain `3일` stays a document search
    }

    let mut d = base;
    let mut parts = Vec::new();
    let mut uses_business = false;
    for (n, unit) in terms {
        let n = if negate { -n } else { n };
        let (name, next) = match unit {
            Unit::Day => ("일", d.add_days(n)),
            Unit::Week => ("주", d.add_days(n * 7)),
            Unit::Month => ("개월", d.add_months(n)?),
            Unit::Year => ("년", d.add_months(n * 12)?),
            Unit::BusinessDay => {
                uses_business = true;
                ("영업일", add_business_days(d, n))
            }
        };
        parts.push(format!("{} {}{}", if n < 0 { "−" } else { "+" }, n.abs(), name));
        d = next;
    }
    let base_text = base_label.unwrap_or_else(|| format!("오늘({})", today.label()));
    let mut expr = format!("{} {}", base_text, parts.join(" "));
    if uses_business {
        expr.push_str(if outside_holiday_table(base, d) {
            " (주말 제외, 공휴일 표 2025–2028 밖)"
        } else {
            " (주말·공휴일 제외)"
        });
    }
    let dday = d.days() - today.days();
    if dday != 0 && base == today {
        expr.push_str(&format!(" · {}", if dday > 0 { format!("D-{}", dday) } else { format!("D+{}", -dday) }));
    }
    Some(vec![(expr, d.label())])
}

#[cfg(test)]
mod tests {
    use super::*;

    fn today() -> Date {
        Date::new(2026, 12, 11).unwrap() // a Friday
    }
    fn res(q: &str) -> Vec<String> {
        evaluate_on(q, today()).into_iter().map(|r| r.1).collect()
    }

    #[test]
    fn calendar_math() {
        assert_eq!(Date::new(1970, 1, 1).unwrap().days(), 0);
        assert_eq!(today().weekday(), 5);
        assert_eq!(Date::from_days(today().days()), today());
        assert_eq!(Date::new(2027, 1, 31).unwrap().add_months(1), Date::new(2027, 2, 28));
        assert_eq!(Date::new(2028, 2, 29).unwrap().add_months(12), Date::new(2029, 2, 28));
        assert!(Date::new(2027, 2, 29).is_none());
        for z in -1000..100_000 {
            assert_eq!(Date::from_days(z).days(), z);
        }
    }

    #[test]
    fn add_and_subtract() {
        assert_eq!(res("오늘+45일"), vec!["2027-01-25 (월)"]);
        assert_eq!(res("오늘 + 45일"), vec!["2027-01-25 (월)"]);
        assert_eq!(res("오늘-3주"), vec!["2026-11-20 (금)"]);
        assert_eq!(res("2026-12-11+100일"), vec!["2027-03-21 (일)"]);
        assert_eq!(res("2026.12.11 + 1개월"), vec!["2027-01-11 (월)"]);
        assert_eq!(res("45일 뒤"), vec!["2027-01-25 (월)"]);
        assert_eq!(res("3주 전"), vec!["2026-11-20 (금)"]);
        assert_eq!(res("내일+1일"), vec!["2026-12-13 (일)"]);
        assert_eq!(res("오늘+1년"), vec!["2027-12-11 (토)"]);
        assert_eq!(res("오늘+2주+3일"), vec!["2026-12-28 (월)"]);
        let rows = evaluate_on("오늘+45일", today());
        assert_eq!(rows[0].0, "오늘(2026-12-11 (금)) + 45일 · D-45");
    }

    #[test]
    fn business_days_skip_weekends_and_holidays() {
        // 12/11(금) → 12/14,15,16,17,18,21,22,23,24 (9) → 12/25 성탄절 skip → 12/28 is the 10th
        assert_eq!(res("영업일 10일 뒤"), vec!["2026-12-28 (월)"]);
        assert_eq!(res("+10영업일"), vec!["2026-12-28 (월)"]);
        assert_eq!(res("오늘+10영업일"), vec!["2026-12-28 (월)"]);
        assert_eq!(res("10영업일 후"), vec!["2026-12-28 (월)"]);
        assert_eq!(res("1영업일 전"), vec!["2026-12-10 (목)"]);
        // 2027 설날 2/6–2/8 + 대체공휴일 2/9: 2/5(금)+1영업일 = 2/10(수)
        assert_eq!(res("2027-02-05+1영업일"), vec!["2027-02-10 (수)"]);
        // 2026 추석 9/24–26, 개천절 대체 10/5: 9/23(수)+1영업일 = 9/28(월)
        assert_eq!(res("2026-09-23 + 1영업일"), vec!["2026-09-28 (월)"]);
        assert_eq!(res("2026-10-02 + 1영업일"), vec!["2026-10-06 (화)"]);
        // 2026 노동절(5/1 금) is a public holiday from 2026
        assert_eq!(res("2026-04-30 + 1영업일"), vec!["2026-05-04 (월)"]);
        // 2028 설날 1/26–1/28
        assert_eq!(res("2028-01-25 + 1영업일"), vec!["2028-01-31 (월)"]);
        assert!(evaluate_on("2029-01-01+1영업일", today())[0].0.contains("공휴일 표 2025–2028 밖"));
    }

    #[test]
    fn holiday_table_is_sane() {
        for (y, m, d, name) in HOLIDAYS {
            let date = Date::new(*y, *m, *d).unwrap_or_else(|| panic!("{y}-{m}-{d}"));
            if name.starts_with("대체공휴일") {
                assert!(!date.is_weekend(), "{y}-{m}-{d} substitute on a weekend");
            }
        }
        let mut sorted = HOLIDAYS.to_vec();
        sorted.sort();
        sorted.dedup_by_key(|h| (h.0, h.1, h.2));
        assert_eq!(sorted.len(), HOLIDAYS.len(), "duplicate dates");
        // Lunar anchors
        assert_eq!(Date::new(2026, 2, 17).unwrap().holiday(), Some("설날"));
        assert_eq!(Date::new(2027, 9, 15).unwrap().holiday(), Some("추석"));
        assert_eq!(Date::new(2028, 5, 2).unwrap().holiday(), Some("부처님오신날"));
        assert_eq!(Date::new(2028, 1, 27).unwrap().holiday(), Some("설날"));
        assert_eq!(HOLIDAYS.len(), 83);
    }

    #[test]
    fn d_day() {
        assert_eq!(res("12/30까지"), vec!["D-19", "영업일 12일"]);
        assert_eq!(res("D-day 12/30"), vec!["D-19", "영업일 12일"]);
        assert_eq!(res("d-day 12/30"), vec!["D-19", "영업일 12일"]);
        assert_eq!(res("디데이 2026-12-30"), vec!["D-19", "영업일 12일"]);
        assert_eq!(res("12월 30일까지"), vec!["D-19", "영업일 12일"]);
        assert_eq!(res("12/11까지")[0], "D-DAY");
        // Already past this year → next year
        assert_eq!(res("1/5까지")[0], "D-25");
        assert_eq!(res("2026-12-01까지")[0], "D+10");
        let rows = evaluate_on("12/30까지", today());
        assert_eq!(rows[0].0, "2026-12-30 (수)까지 · 19일 남음");
    }

    #[test]
    fn spans() {
        assert_eq!(res("2026-12-20~2026-12-10"), vec!["10일"]);
        assert_eq!(res("2027-12-20~1/5"), vec!["16일"]);
        assert_eq!(res("12/11~2027-01-05"), vec!["25일"]);
        assert_eq!(res("12/20부터 1/5까지"), vec!["16일"]);
        assert!(evaluate_on("12/11~12/18", today())[0].0.contains("양끝 포함 8일 · 영업일 5일"));
    }

    #[test]
    fn leaves_other_queries_alone() {
        for q in [
            "1+1", "12/30", "2025", "3일", "견적서", "오늘", "2026-12-11", "3월 정산", "12-30", "12/30 견적서",
            "1억2천", "n 오늘", "오늘 회의록", "2026년 매출", "+3일 전",
        ] {
            assert!(evaluate_on(q, today()).is_empty(), "{q}");
        }
    }

    #[test]
    fn local_today_is_available() {
        let t = local_today().expect("localtime_r");
        assert!(t.y >= 2024);
    }

    #[test]
    fn shows_up_as_calculator_rows_in_instant_search() {
        use crate::models::{InstantItem, InstantSearchRequest};
        let db = crate::db::Database::open_in_memory().unwrap();
        let run = |q: &str| -> Vec<String> {
            let req: InstantSearchRequest =
                serde_json::from_str(&format!("{{\"query\":{:?}}}", q)).unwrap();
            crate::search::instant::instant_search(&db, &req)
                .unwrap()
                .items
                .into_iter()
                .filter_map(|i| match i {
                    InstantItem::Calculator { result, .. } => Some(result),
                    _ => None,
                })
                .collect()
        };
        let today = local_today().unwrap();
        assert!(run(".pdf 오늘+1일").is_empty());
        assert_eq!(run("오늘+0일"), vec![today.label()]);
        assert_eq!(run("1+1"), vec!["2".to_string()]);
        assert!(run("견적서").is_empty());
        assert_eq!(run(&format!("{}-{}-{}까지", today.y, today.m, today.d))[0], "D-DAY");
    }
}
