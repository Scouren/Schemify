//! One logical SPICE line → its tokens: inline comments cut, `k = v`
//! assignments glued, case folded outside `"…"` strings.
//!
//! No spec clause: the practical subset ngspice and xschem/CDL output use
//! (see `parse`). Separate from the `interop` plugin's scanner on purpose.
//!
//! Contents:
//! - crate-only: `fn first_word_lower(line: &str) -> String`,
//!   `fn strip_inline_comment(s: &str) -> &str`,
//!   `fn tokenize(s: &str, parens_are_space: bool) -> Vec<String>`,
//!   `fn key_of(t: &str) -> Option<&str>`,
//!   `fn split_kv(t: &str) -> Option<(String, String)>`,
//!   `fn lower_outside_dquotes(s: &str) -> String`

/// The first whitespace-separated word of `line`, lowercased (`""` when blank).
pub(crate) fn first_word_lower(line: &str) -> String {
    let word = line
        .split_whitespace()
        .next()
        .unwrap_or("")
        .to_ascii_lowercase();
    assert!(!word.contains(char::is_whitespace));
    assert!(
        word.len() <= line.len(),
        "ASCII lowercasing keeps the length"
    );
    word
}

/// Cuts at `;` or at a whitespace-delimited `$`, outside quotes.
pub(crate) fn strip_inline_comment(s: &str) -> &str {
    let b = s.as_bytes();
    let cut = 'scan: {
        let mut quote = 0u8;
        for i in 0..b.len() {
            let c = b[i];
            if quote != 0 {
                if c == quote {
                    quote = 0;
                }
                continue;
            }
            match c {
                b'\'' | b'"' => quote = c,
                b';' => break 'scan i,
                b'$' => {
                    let before = i == 0 || b[i - 1].is_ascii_whitespace();
                    let after = i + 1 == b.len() || b[i + 1].is_ascii_whitespace();
                    if before && after {
                        break 'scan i;
                    }
                }
                _ => {}
            }
        }
        b.len()
    };
    assert!(cut <= b.len());
    let kept = s[..cut].trim_end();
    assert!(
        s.starts_with(kept),
        "a comment is cut off the end, never the middle"
    );
    kept
}

/// Splits on whitespace outside `'…'`, `"…"`, `{…}` and `(…)`, then glues
/// `k = v`, `k= v` and `k =v` into one `k=v` token. With `parens_are_space`,
/// `(` `)` outside quotes separate tokens instead (`.model` cards).
pub(crate) fn tokenize(s: &str, parens_are_space: bool) -> Vec<String> {
    let mut raw: Vec<String> = Vec::new();
    let mut cur = String::new();
    let mut quote: Option<char> = None;
    let mut brace = 0u32;
    let mut paren = 0u32;
    for c in s.chars() {
        if let Some(q) = quote {
            cur.push(c);
            if c == q {
                quote = None;
            }
            continue;
        }
        if brace > 0 {
            cur.push(c);
            if c == '{' {
                brace += 1;
            } else if c == '}' {
                brace -= 1;
            }
            continue;
        }
        let separator = if parens_are_space {
            c.is_whitespace() || c == '(' || c == ')'
        } else {
            c.is_whitespace() && paren == 0
        };
        if separator {
            if !cur.is_empty() {
                raw.push(std::mem::take(&mut cur));
            }
            continue;
        }
        match c {
            '\'' | '"' => quote = Some(c),
            '{' => brace = 1,
            '(' => paren += 1,
            ')' => paren = paren.saturating_sub(1),
            _ => {}
        }
        cur.push(c);
    }
    if !cur.is_empty() {
        raw.push(cur);
    }

    let mut out: Vec<String> = Vec::with_capacity(raw.len());
    debug_assert!(raw.iter().all(|t| !t.is_empty()));
    let mut i = 0;
    while i < raw.len() {
        let t = &raw[i];
        let next = raw.get(i + 1);
        match (out.last_mut(), next) {
            (Some(last), _) if t == "=" => {
                last.push('=');
                last.push_str(next.map_or("", String::as_str));
                i += 2;
            }
            (Some(last), _) if t.starts_with('=') => {
                last.push_str(t);
                i += 1;
            }
            (_, Some(n)) if t.ends_with('=') && key_of(t).is_some() => {
                out.push(format!("{t}{n}"));
                i += 2;
            }
            _ => {
                out.push(t.clone());
                i += 1;
            }
        }
    }
    // Gluing only ever joins tokens.
    assert!(out.len() <= raw.len());
    debug_assert!(out.iter().all(|t| !t.is_empty()));
    out
}

/// The `k` of a `k=v` token: a non-empty key with no quote, brace or paren.
pub(crate) fn key_of(t: &str) -> Option<&str> {
    let eq = t.find('=')?;
    let key = &t[..eq];
    let plain = !key.is_empty() && !key.contains(['\'', '"', '{', '(', ')', '[']);
    assert_eq!(t.as_bytes()[eq], b'=');
    assert!(!key.contains('='), "the key ends at the first `=`");
    plain.then_some(key)
}

/// `k=v` as its key lowercased and its value lowercased outside `"…"`
/// strings; `None` when `t` has no plain key (see [`key_of`]).
pub(crate) fn split_kv(t: &str) -> Option<(String, String)> {
    let key = key_of(t)?;
    assert!(key.len() < t.len(), "the `=` follows the key");
    let kv = (
        key.to_ascii_lowercase(),
        lower_outside_dquotes(&t[key.len() + 1..]),
    );
    assert_eq!(kv.0.len(), key.len());
    Some(kv)
}

/// Lowercases everything except `"…"` string contents (file names in XSPICE
/// / d_cosim parameters are case-sensitive).
pub(crate) fn lower_outside_dquotes(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut in_str = false;
    for c in s.chars() {
        if c == '"' {
            in_str = !in_str;
        }
        if in_str {
            out.push(c);
        } else {
            out.extend(c.to_lowercase());
        }
    }
    // Lowercasing never drops a character, nor adds or removes a `"`.
    debug_assert!(out.chars().count() >= s.chars().count());
    debug_assert_eq!(out.matches('"').count(), s.matches('"').count());
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tokenizer_glues_assignments_and_respects_quotes() {
        let t = tokenize(
            "M1 d g s b nch W = 1u L= 2u ad='a * b' x ={1 + 2} s=\"A B\"",
            false,
        );
        assert_eq!(
            t,
            [
                "M1",
                "d",
                "g",
                "s",
                "b",
                "nch",
                "W=1u",
                "L=2u",
                "ad='a * b'",
                "x={1 + 2}",
                "s=\"A B\""
            ]
        );
        let m = tokenize(".model n1 nmos(level=1 vto = 0.7)", true);
        assert_eq!(m, [".model", "n1", "nmos", "level=1", "vto=0.7"]);
    }

    #[test]
    fn inline_comments_but_not_cdl_dollar() {
        assert_eq!(strip_inline_comment("R1 a b 1k ; note"), "R1 a b 1k");
        assert_eq!(strip_inline_comment("R1 a b 1k $ note"), "R1 a b 1k");
        assert_eq!(
            strip_inline_comment("R1 a b 1 $SUB=sub! $[rppd] w=1"),
            "R1 a b 1 $SUB=sub! $[rppd] w=1"
        );
        assert_eq!(strip_inline_comment("V1 a 0 'x;y'"), "V1 a 0 'x;y'");
    }
}
