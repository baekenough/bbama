const CHOSEONG: [char; 19] = [
    'ㄱ', 'ㄲ', 'ㄴ', 'ㄷ', 'ㄸ', 'ㄹ', 'ㅁ', 'ㅂ', 'ㅃ', 'ㅅ', 'ㅆ', 'ㅇ', 'ㅈ', 'ㅉ', 'ㅊ', 'ㅋ',
    'ㅌ', 'ㅍ', 'ㅎ',
];

const JUNGSEONG: [char; 21] = [
    'ㅏ', 'ㅐ', 'ㅑ', 'ㅒ', 'ㅓ', 'ㅔ', 'ㅕ', 'ㅖ', 'ㅗ', 'ㅘ', 'ㅙ', 'ㅚ', 'ㅛ', 'ㅜ', 'ㅝ', 'ㅞ',
    'ㅟ', 'ㅠ', 'ㅡ', 'ㅢ', 'ㅣ',
];

const JONGSEONG: [Option<char>; 28] = [
    None,
    Some('ㄱ'),
    Some('ㄲ'),
    Some('ㄳ'),
    Some('ㄴ'),
    Some('ㄵ'),
    Some('ㄶ'),
    Some('ㄷ'),
    Some('ㄹ'),
    Some('ㄺ'),
    Some('ㄻ'),
    Some('ㄼ'),
    Some('ㄽ'),
    Some('ㄾ'),
    Some('ㄿ'),
    Some('ㅀ'),
    Some('ㅁ'),
    Some('ㅂ'),
    Some('ㅄ'),
    Some('ㅅ'),
    Some('ㅆ'),
    Some('ㅇ'),
    Some('ㅈ'),
    Some('ㅊ'),
    Some('ㅋ'),
    Some('ㅌ'),
    Some('ㅍ'),
    Some('ㅎ'),
];

/// Compose macOS APFS NFD Hangul Jamo sequences (U+1100..U+11FF) into standard NFC syllables (U+AC00..U+D7A3).
/// Crucial on macOS where filenames/folder paths returned by the filesystem are NFD while typed queries are NFC.
pub fn normalize_hangul_nfc(s: &str) -> String {
    let chars: Vec<char> = s.chars().collect();
    let mut out = String::with_capacity(s.len());
    let mut i = 0;
    while i < chars.len() {
        let c = chars[i] as u32;
        if (0x1100..=0x1112).contains(&c) && i + 1 < chars.len() {
            let v = chars[i + 1] as u32;
            if (0x1161..=0x1175).contains(&v) {
                let l_idx = c - 0x1100;
                let v_idx = v - 0x1161;
                let mut t_idx = 0u32;
                let mut step = 2;
                if i + 2 < chars.len() {
                    let t = chars[i + 2] as u32;
                    if (0x11A8..=0x11C2).contains(&t) {
                        t_idx = t - 0x11A7;
                        step = 3;
                    }
                }
                let syllable = 0xAC00 + (l_idx * 21 + v_idx) * 28 + t_idx;
                if let Some(ch) = char::from_u32(syllable) {
                    out.push(ch);
                    i += step;
                    continue;
                }
            }
        }
        out.push(chars[i]);
        i += 1;
    }
    out
}

pub fn is_choseong_char(c: char) -> bool {
    CHOSEONG.contains(&c)
}

pub fn extract_choseong(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        let code = c as u32;
        if (0xAC00..=0xD7A3).contains(&code) {
            let idx = ((code - 0xAC00) / 588) as usize;
            out.push(CHOSEONG[idx]);
        } else {
            for lc in c.to_lowercase() {
                out.push(lc);
            }
        }
    }
    out
}

pub fn decompose_jamo(s: &str) -> String {
    let mut out = String::with_capacity(s.len() * 2);
    for c in s.chars() {
        let code = c as u32;
        if (0xAC00..=0xD7A3).contains(&code) {
            let offset = code - 0xAC00;
            let cho = (offset / 588) as usize;
            let jung = ((offset % 588) / 28) as usize;
            let jong = (offset % 28) as usize;
            out.push(CHOSEONG[cho]);
            out.push(JUNGSEONG[jung]);
            if let Some(j) = JONGSEONG[jong] {
                out.push(j);
            }
        } else {
            for lc in c.to_lowercase() {
                out.push(lc);
            }
        }
    }
    out
}

/// High-speed fuzzy matcher supporting English, Korean syllables, Jamo, and Choseong (e.g. "ㅋㅋㅇ" -> "카카오톡").
pub fn fuzzy_score(query: &str, target: &str) -> Option<f64> {
    let q = query.trim().to_lowercase();
    if q.is_empty() {
        return None;
    }
    let t = target.to_lowercase();

    if let Some(score) = literal(&q, &t) {
        return Some(score);
    }

    // 4. Choseong match (when query consists of Hangul choseong consonants)
    let q_chars: Vec<char> = q.chars().filter(|c| !c.is_whitespace()).collect();
    if !q_chars.is_empty() && q_chars.iter().all(|c| is_choseong_char(*c)) {
        let t_cho = extract_choseong(&t);
        let q_cho: String = q_chars.iter().collect();
        if let Some(score) = initials(&q_cho, &t_cho, &t) {
            return Some(score);
        }
    }

    // 5. Subsequence match on Jamo decomposition (handles typing partial Hangul & English acronyms like "vsc")
    let q_jamo: Vec<char> = decompose_jamo(&q)
        .chars()
        .filter(|c| !c.is_whitespace())
        .collect();
    let t_jamo: Vec<char> = decompose_jamo(&t).chars().collect();
    subsequence_score(&q_jamo, &t_jamo)
}

fn literal(q: &str, t: &str) -> Option<f64> {
    if t == q {
        return Some(1000.0);
    }
    if t.starts_with(q) {
        return Some(850.0 - t.chars().count() as f64 * 0.5);
    }
    t.find(q).map(|p| 700.0 - p as f64 * 2.0)
}

fn initials(q: &str, cho: &str, t: &str) -> Option<f64> {
    if cho.starts_with(q) {
        return Some(780.0 - t.chars().count() as f64 * 0.5);
    }
    cho.find(q).map(|p| 650.0 - p as f64 * 2.0)
}

pub(super) struct CachedName {
    lower: Box<str>,
    cho: Box<str>,
    jamo: Box<[char]>,
}

impl CachedName {
    pub(super) fn new(s: &str) -> Self {
        let lower = s.to_lowercase().into_boxed_str();
        let cho = extract_choseong(&lower).into_boxed_str();
        let jamo = decompose_jamo(&lower).chars().collect();
        Self { lower, cho, jamo }
    }

    pub(super) fn choseong_score(&self, query: &str, compact: &str, chars: &[char]) -> Option<f64> {
        literal(query, &self.lower)
            .or_else(|| initials(compact, &self.cho, &self.lower))
            .or_else(|| subsequence_score(chars, &self.jamo))
    }
}

fn subsequence_score(q: &[char], t: &[char]) -> Option<f64> {
    if q.is_empty() || q.len() > t.len() {
        return None;
    }
    let mut qi = 0usize;
    let mut consecutive = 0usize;
    let mut score = 400.0;
    let mut first_match = None;

    for (ti, &tc) in t.iter().enumerate() {
        if tc == q[qi] {
            if first_match.is_none() {
                first_match = Some(ti);
            }
            if ti == 0 || matches!(t.get(ti.wrapping_sub(1)), Some(' ' | '-' | '_' | '.')) {
                score += 25.0; // word boundary bonus
            }
            score += (consecutive as f64) * 15.0;
            consecutive += 1;
            qi += 1;
            if qi == q.len() {
                let start_penalty = (first_match.unwrap_or(0) as f64) * 2.0;
                let len_penalty = ((t.len() - q.len()) as f64) * 0.8;
                return Some((score - start_penalty - len_penalty).max(50.0));
            }
        } else {
            consecutive = 0;
        }
    }
    None
}

/// 한/영 오타 변환 (dkssud -> 안녕, ㅗ디ㅣㅐ -> hello) for the launcher.
pub mod typo;
