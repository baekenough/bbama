/// Lightweight arithmetic expression evaluator for Spotlight-style quick calculations.
/// Supports +, -, *, /, %, ^, parentheses, commas in numbers, and unary +/-.
/// Digits joined by at least two hyphens, nothing else, 8+ digits in total.
fn looks_like_hyphenated_number(s: &str) -> bool {
    let groups: Vec<&str> = s.split('-').collect();
    groups.len() >= 3
        && groups.iter().all(|g| !g.is_empty() && g.chars().all(|c| c.is_ascii_digit()))
        && groups.iter().map(|g| g.len()).sum::<usize>() >= 8
}

pub fn evaluate_expression(input: &str) -> Option<String> {
    let trimmed = input.trim();
    if trimmed.is_empty() || trimmed.len() > 120 {
        return None;
    }
    // Must contain at least one digit and at least one operator so plain numbers don't trigger calculator
    let has_digit = trimmed.chars().any(|c| c.is_ascii_digit());
    let has_op = trimmed
        .chars()
        .any(|c| matches!(c, '+' | '-' | '*' | '/' | '%' | '^' | '×' | '÷'));
    if !has_digit || !has_op {
        return None;
    }
    // Hyphen-joined ID numbers (waybills 6894-1234-5678, phones 010-1234-5678, accounts, dates
    // 2026-12-14) are not subtraction; showing "-18" on top of a pasted number is noise.
    if looks_like_hyphenated_number(trimmed) {
        return None;
    }

    let normalized = trimmed
        .replace('×', "*")
        .replace('÷', "/")
        .replace(',', "");
    let tokens = tokenize(&normalized)?;
    if tokens.is_empty() {
        return None;
    }

    let mut parser = Parser { tokens, pos: 0 };
    let val = parser.parse_expr()?;
    if parser.pos != parser.tokens.len() || !val.is_finite() {
        return None;
    }
    Some(format_number(val))
}

#[derive(Debug, Clone, PartialEq)]
enum Token {
    Num(f64),
    Plus,
    Minus,
    Star,
    Slash,
    Percent,
    Caret,
    LParen,
    RParen,
}

fn tokenize(s: &str) -> Option<Vec<Token>> {
    let bytes = s.as_bytes();
    let mut i = 0;
    let mut out = Vec::new();
    while i < bytes.len() {
        let b = bytes[i];
        if b.is_ascii_whitespace() {
            i += 1;
            continue;
        }
        if b.is_ascii_digit() || b == b'.' {
            let start = i;
            let mut dots = 0;
            while i < bytes.len() && (bytes[i].is_ascii_digit() || bytes[i] == b'.') {
                if bytes[i] == b'.' {
                    dots += 1;
                }
                i += 1;
            }
            if dots > 1 {
                return None;
            }
            let num: f64 = s[start..i].parse().ok()?;
            out.push(Token::Num(num));
            continue;
        }
        let tok = match b {
            b'+' => Token::Plus,
            b'-' => Token::Minus,
            b'*' => Token::Star,
            b'/' => Token::Slash,
            b'%' => Token::Percent,
            b'^' => Token::Caret,
            b'(' => Token::LParen,
            b')' => Token::RParen,
            _ => return None,
        };
        out.push(tok);
        i += 1;
    }
    Some(out)
}

struct Parser {
    tokens: Vec<Token>,
    pos: usize,
}

impl Parser {
    fn peek(&self) -> Option<&Token> {
        self.tokens.get(self.pos)
    }

    fn next(&mut self) -> Option<Token> {
        let t = self.tokens.get(self.pos)?.clone();
        self.pos += 1;
        Some(t)
    }

    fn parse_expr(&mut self) -> Option<f64> {
        let mut lhs = self.parse_term()?;
        while let Some(tok) = self.peek() {
            match tok {
                Token::Plus => {
                    self.next();
                    lhs += self.parse_term()?;
                }
                Token::Minus => {
                    self.next();
                    lhs -= self.parse_term()?;
                }
                _ => break,
            }
        }
        Some(lhs)
    }

    fn parse_term(&mut self) -> Option<f64> {
        let mut lhs = self.parse_power()?;
        while let Some(tok) = self.peek() {
            match tok {
                Token::Star => {
                    self.next();
                    lhs *= self.parse_power()?;
                }
                Token::Slash => {
                    self.next();
                    let rhs = self.parse_power()?;
                    if rhs == 0.0 {
                        return None;
                    }
                    lhs /= rhs;
                }
                Token::Percent => {
                    self.next();
                    let rhs = self.parse_power()?;
                    if rhs == 0.0 {
                        return None;
                    }
                    lhs %= rhs;
                }
                _ => break,
            }
        }
        Some(lhs)
    }

    fn parse_power(&mut self) -> Option<f64> {
        let base = self.parse_unary()?;
        if matches!(self.peek(), Some(Token::Caret)) {
            self.next();
            let exp = self.parse_power()?;
            return Some(base.powf(exp));
        }
        Some(base)
    }

    fn parse_unary(&mut self) -> Option<f64> {
        match self.peek() {
            Some(Token::Plus) => {
                self.next();
                self.parse_unary()
            }
            Some(Token::Minus) => {
                self.next();
                Some(-self.parse_unary()?)
            }
            _ => self.parse_primary(),
        }
    }

    fn parse_primary(&mut self) -> Option<f64> {
        match self.next()? {
            Token::Num(n) => Some(n),
            Token::LParen => {
                let v = self.parse_expr()?;
                if self.next() != Some(Token::RParen) {
                    return None;
                }
                Some(v)
            }
            _ => None,
        }
    }
}

fn format_number(val: f64) -> String {
    let rounded = if (val - val.round()).abs() < 1e-9 && val.abs() < 1e15 {
        val.round()
    } else {
        (val * 1e6).round() / 1e6
    };

    if (rounded - rounded.trunc()).abs() < 1e-9 && rounded.abs() < 1e15 {
        format_with_commas(rounded as i64)
    } else {
        let s = format!("{:.6}", rounded);
        let trimmed = s.trim_end_matches('0').trim_end_matches('.');
        if let Some((int_part, frac_part)) = trimmed.split_once('.') {
            if let Ok(iv) = int_part.parse::<i64>() {
                return format!("{}.{}", format_with_commas(iv), frac_part);
            }
        }
        trimmed.to_string()
    }
}

fn format_with_commas(n: i64) -> String {
    let neg = n < 0;
    let digits: Vec<char> = n.unsigned_abs().to_string().chars().collect();
    let mut out = String::new();
    for (idx, c) in digits.iter().enumerate() {
        if idx > 0 && (digits.len() - idx) % 3 == 0 {
            out.push(',');
        }
        out.push(*c);
    }
    if neg {
        format!("-{}", out)
    } else {
        out
    }
}

#[cfg(test)]
mod hyphenated_number_tests {
    use super::evaluate_expression;

    #[test]
    fn id_numbers_are_not_subtraction() {
        for q in ["6894-1234-5678", "010-1234-5678", "123-456-789012", "2026-12-14", "110-123-456789"] {
            assert_eq!(evaluate_expression(q), None, "{q}");
        }
    }

    #[test]
    fn real_subtraction_still_works() {
        assert_eq!(evaluate_expression("100-20-5").as_deref(), Some("75"));
        assert_eq!(evaluate_expression("1000-250").as_deref(), Some("750"));
        assert!(evaluate_expression("5000 - 1200 - 300").is_some());
        assert!(evaluate_expression("1+1").is_some());
    }
}
