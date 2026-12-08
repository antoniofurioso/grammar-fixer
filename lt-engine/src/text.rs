//! Sentence splitting and word tokenization, modelled on LanguageTool's English tokenizer:
//! punctuation becomes its own token, contractions split as "do|n't", "it|'s", "ca|n't",
//! hyphenated words stay whole, whitespace is remembered as `space_before`.

#[derive(Debug, Clone)]
pub struct RawToken {
    pub text: String,
    /// Byte offsets in the original text.
    pub start: usize,
    pub end: usize,
    pub space_before: bool,
}

const ABBREVIATIONS: &[&str] = &[
    "mr", "mrs", "ms", "dr", "prof", "sr", "jr", "st", "vs", "etc", "e.g", "i.e", "approx", "dept", "est", "inc",
    "ltd", "co", "corp", "no", "vol", "fig", "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct",
    "nov", "dec", "mon", "tue", "wed", "thu", "fri", "sat", "sun", "u.s", "u.k", "a.m", "p.m", "ph.d", "rev", "gen",
    "col", "lt", "sgt", "capt", "gov", "sen", "rep", "mt", "ft", "al", "cf", "ca", "viz",
];

/// Splits text into sentence byte ranges.
pub fn sentences(text: &str) -> Vec<(usize, usize)> {
    let b = text.as_bytes();
    let chars: Vec<(usize, char)> = text.char_indices().collect();
    let mut out = vec![];
    let mut start = 0;
    let mut i = 0;
    while i < chars.len() {
        let (pos, c) = chars[i];
        if c == '\n' {
            // A line break ends a sentence (lists, chat lines, paragraphs).
            if text[start..pos].trim().len() > 0 { out.push((start, pos)); }
            start = pos + 1;
            i += 1;
            continue;
        }
        if matches!(c, '.' | '!' | '?' | '…') {
            // Swallow repeated terminators and closing quotes/brackets.
            let mut j = i + 1;
            while j < chars.len() && matches!(chars[j].1, '.' | '!' | '?' | '…' | '"' | '\'' | '”' | '’' | ')' | ']') { j += 1; }
            let end = if j < chars.len() { chars[j].0 } else { b.len() };
            let next_is_space = j < chars.len() && chars[j].1.is_whitespace();
            let at_end = j >= chars.len();
            if c == '.' && !at_end {
                // Abbreviation or initial ("Mr.", "e.g.", "J. Smith") or decimal number: not an end.
                let word: String = text[start..pos].rsplit(|ch: char| ch.is_whitespace() || ch == '(').next().unwrap_or("").to_lowercase();
                let word = word.trim_end_matches('.');
                let next_char = chars[j..].iter().map(|x| x.1).find(|ch| !ch.is_whitespace());
                let next_lower = next_char.map_or(false, |ch| ch.is_lowercase() || ch.is_ascii_digit());
                if ABBREVIATIONS.contains(&word) || (word.chars().count() == 1 && word.chars().all(char::is_alphabetic)) || next_lower || !next_is_space {
                    i = j;
                    continue;
                }
            }
            if next_is_space || at_end {
                out.push((start, end));
                start = end;
            }
            i = j;
            continue;
        }
        i += 1;
    }
    if text[start..].trim().len() > 0 { out.push((start, text.len())); }
    out
}

fn is_word_char(c: char) -> bool { c.is_alphanumeric() || c == '_' || c == '@' || c == '#' }

/// Tokenizes one sentence (offsets relative to the whole text via `base`).
pub fn tokenize(text: &str, base: usize) -> Vec<RawToken> {
    let chars: Vec<(usize, char)> = text.char_indices().collect();
    let n = chars.len();
    let mut out: Vec<RawToken> = vec![];
    let mut space = false;
    let mut i = 0;
    let push = |out: &mut Vec<RawToken>, a: usize, b: usize, space: &mut bool| {
        out.push(RawToken { text: text[a..b].to_string(), start: base + a, end: base + b, space_before: *space });
        *space = false;
    };
    let pos = |k: usize| if k < n { chars[k].0 } else { text.len() };
    while i < n {
        let c = chars[i].1;
        if c.is_whitespace() { space = true; i += 1; continue; }
        if is_word_char(c) {
            // Word: letters/digits, keeping inner hyphens, dots in URLs/e-mails, and apostrophes for now.
            let mut j = i + 1;
            while j < n {
                let ch = chars[j].1;
                let next_word = j + 1 < n && is_word_char(chars[j + 1].1);
                if is_word_char(ch) { j += 1; continue; }
                if (ch == '-' || ch == '‐') && next_word { j += 1; continue; }
                if (ch == '\'' || ch == '’') && next_word { j += 1; continue; }
                // URL / e-mail / domain: keep dots and slashes between word chars.
                if (ch == '.' || ch == '/' || ch == ':') && next_word {
                    let w = &text[pos(i)..pos(j)];
                    if w.contains('@') || w.starts_with("http") || w.starts_with("www") { j += 1; continue; }
                }
                break;
            }
            let word = &text[pos(i)..pos(j)];
            split_word(word, pos(i), base, &mut out, &mut space);
            i = j;
            continue;
        }
        // Single punctuation / symbol token.
        push(&mut out, pos(i), pos(i + 1), &mut space);
        i += 1;
    }
    out
}

/// Splits contractions like LanguageTool: don't → do|n't, can't → ca|n't, it's → it|'s.
fn split_word(word: &str, a: usize, base: usize, out: &mut Vec<RawToken>, space: &mut bool) {
    let norm = word.replace('’', "'");
    let lower = norm.to_lowercase();
    let mut cut: Option<usize> = None; // byte index in `word` where the clitic starts
    if lower.ends_with("n't") && lower.len() > 3 {
        cut = word.char_indices().rev().nth(2).map(|x| x.0); // start of "n't"
    } else {
        for suf in ["'s", "'re", "'ve", "'ll", "'d", "'m"] {
            if lower.ends_with(suf) && lower.len() > suf.len() {
                let chars_in_suffix = suf.chars().count();
                let idx = word.char_indices().rev().nth(chars_in_suffix - 1).map(|x| x.0).unwrap();
                cut = Some(idx);
                break;
            }
        }
    }
    let mut emit = |s: usize, e: usize, out: &mut Vec<RawToken>, space: &mut bool| {
        out.push(RawToken { text: word[s..e].to_string(), start: base + a + s, end: base + a + e, space_before: *space });
        *space = false;
    };
    match cut {
        Some(c) if c > 0 => { emit(0, c, out, space); emit(c, word.len(), out, space); }
        _ => {
            // Other inner apostrophes (o'clock, rock'n'roll) stay; trailing possessive "students'" handled by caller as punct.
            emit(0, word.len(), out, space);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn toks(s: &str) -> Vec<String> { tokenize(s, 0).into_iter().map(|t| t.text).collect() }

    #[test]
    fn contractions() {
        assert_eq!(toks("I don't think it's John's car, isn't it?"),
                   ["I", "do", "n't", "think", "it", "'s", "John", "'s", "car", ",", "is", "n't", "it", "?"]);
        assert_eq!(toks("I can't and won't"), ["I", "ca", "n't", "and", "wo", "n't"]);
        assert_eq!(toks("e-mail me at a@b.com"), ["e-mail", "me", "at", "a@b.com"]);
    }

    #[test]
    fn sentence_split() {
        let t = "Mr. Smith arrived. He was late! Was he? Yes, e.g. this one.";
        let s: Vec<&str> = sentences(t).into_iter().map(|(a, b)| t[a..b].trim()).collect();
        assert_eq!(s, ["Mr. Smith arrived.", "He was late!", "Was he?", "Yes, e.g. this one."]);
    }
}
