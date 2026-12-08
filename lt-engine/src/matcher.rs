//! Matches compiled patterns against analyzed sentences (LanguageTool pattern semantics).

use crate::analysis::Token;
use crate::rules::{Elem, Scope, TextTest};

/// Per-element matched token ranges [start, end).
pub type Caps = Vec<(usize, usize)>;

fn text_test(t: &TextTest, s: &str, lower: &str, cs: bool) -> bool {
    match t {
        TextTest::Any => true,
        TextTest::Exact(x) => if cs { s == &**x } else { lower == &**x },
        TextTest::Set(set) => set.contains(if cs { s } else { lower }),
        TextTest::Re(r) => r.is_match(s),
    }
}

/// Does the element (ignoring exceptions and repetition) accept this token?
pub fn token_test(e: &Elem, tok: &Token) -> bool {
    if !e.and.is_empty() {
        return e.and.iter().all(|x| token_test(x, tok) && !excepted_current(x, tok));
    }
    if !e.or.is_empty() {
        return e.or.iter().any(|x| token_test(x, tok) && !excepted_current(x, tok));
    }
    if let Some(sp) = e.space { if tok.space_before != sp { return false; } }
    if let Some(c) = &e.chunk { if !tok.chunks.iter().any(|t| c.is_match(t)) { return false; } }
    let has_text = !matches!(e.text, TextTest::Any);

    // Inflected + postag, both positive: the same reading must satisfy both.
    if e.infl && e.pos.is_some() && !e.neg && !e.neg_pos {
        let pos = e.pos.as_ref().unwrap();
        return tok.readings.iter().any(|r| text_test(&e.text, &r.lemma, &r.lemma_lower, e.cs) && pos.is_match(&r.tag));
    }
    if has_text {
        let ok = if e.infl {
            tok.readings.iter().any(|r| text_test(&e.text, &r.lemma, &r.lemma_lower, e.cs))
        } else {
            text_test(&e.text, &tok.text, &tok.lower, e.cs)
        };
        if ok == e.neg { return false; }
    } else if e.neg && e.pos.is_none() {
        return false;
    }
    if let Some(pos) = &e.pos {
        let any = tok.readings.iter().any(|r| pos.is_match(&r.tag));
        if any == e.neg_pos { return false; }
    }
    true
}

fn excepted_current(e: &Elem, tok: &Token) -> bool {
    e.exc.iter().any(|x| x.scope == Scope::Current && token_test(x, tok))
}

pub struct Matcher<'a> {
    pub elems: &'a [Elem],
    pub toks: &'a [Token],
}

impl<'a> Matcher<'a> {
    /// All matches (start positions tried left to right). Returns captures per match.
    pub fn find_all(&self) -> Vec<Caps> {
        let mut out = vec![];
        if self.elems.is_empty() { return out; }
        let mut caps = vec![(0, 0); self.elems.len()];
        for start in 0..self.toks.len() {
            if self.rec(0, start, &mut caps) {
                // A match must consume at least one token.
                let first = caps.iter().map(|c| c.0).min().unwrap_or(start);
                let last = caps.iter().map(|c| c.1).max().unwrap_or(start);
                if last > first { out.push(caps.clone()); }
            }
        }
        out
    }

    fn ok_at(&self, e: &Elem, p: usize, caps: &Caps) -> bool {
        let tok = &self.toks[p];
        if tok.immune_all { return false; }
        if !token_test(e, tok) || excepted_current(e, tok) { return false; }
        if let Some(r) = &e.reference {
            // Back-reference: same text as an earlier element.
            let no = r.no.saturating_sub(1);
            if no >= caps.len() { return false; }
            let (a, b) = caps[no];
            if b <= a { return false; }
            let refd: Vec<&str> = self.toks[a..b].iter().map(|t| t.lower.as_str()).collect();
            if refd.join(" ") != tok.lower { return false; }
        }
        true
    }

    fn rec(&self, ei: usize, p: usize, caps: &mut Caps) -> bool {
        if ei == self.elems.len() { return true; }
        let e = &self.elems[ei];
        let n = self.toks.len();
        // How many consecutive tokens this element can take.
        let mut k = 0;
        while k < e.max && p + k < n && self.ok_at(e, p + k, caps) { k += 1; }
        if k < e.min { return false; }
        for reps in (e.min..=k).rev() {
            // previous-scope exceptions look at the token before this element
            if reps > 0 && p > 0 && e.exc.iter().any(|x| x.scope == Scope::Previous && token_test(x, &self.toks[p - 1])) {
                continue;
            }
            caps[ei] = (p, p + reps);
            let after = p + reps;
            let max_skip = if e.skip < 0 { n.saturating_sub(after) } else { e.skip as usize };
            let next_exc: Vec<&Elem> = e.exc.iter().filter(|x| x.scope == Scope::Next).collect();
            if e.skip == 0 && after < n && next_exc.iter().any(|x| token_test(x, &self.toks[after])) {
                continue;
            }
            for s in 0..=max_skip {
                let q = after + s;
                if q > n { break; }
                if s > 0 {
                    let skipped = &self.toks[q - 1];
                    // A skipped token matching a next-scope exception stops the skip.
                    if next_exc.iter().any(|x| token_test(x, skipped)) { break; }
                }
                if self.rec(ei + 1, q, caps) { return true; }
                if ei + 1 == self.elems.len() { break; }
            }
        }
        false
    }
}
