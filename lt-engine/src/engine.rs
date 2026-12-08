//! The engine: loads the converted LanguageTool data, analyzes text, runs disambiguation and rules.

use std::collections::{HashMap, HashSet};
use std::io::Read;

use crate::analysis::{self, Reading, Sentence, Token};
use crate::dict::Dictionary;
use crate::matcher::{Caps, Matcher};
use crate::rules::*;

/// One problem found. Offsets are byte offsets into the checked text.
#[derive(Debug, Clone, PartialEq)]
pub struct RuleMatch {
    pub rule_id: String,
    pub sub: usize,
    pub category: String,
    pub message: String,
    pub short: Option<String>,
    pub start: usize,
    pub end: usize,
    pub suggestions: Vec<String>,
}

struct Rule {
    j: JRule,
    elems: Vec<Elem>,
    anti: std::sync::Arc<Vec<Vec<Elem>>>,
    regexp: Option<Re>,
    req: Vec<Vec<String>>,
}

struct Disambig {
    j: JDisambig,
    elems: Vec<Elem>,
    anti: Vec<Vec<Elem>>,
    pos: Option<Re>,
    req: Vec<Vec<String>>,
}

#[derive(Debug, Default, Clone)]
pub struct Stats {
    pub rules_total: usize,
    pub rules_loaded: usize,
    pub off_by_default: usize,
    pub unsupported: HashMap<String, usize>,
    pub disambig_loaded: usize,
}

pub struct Engine {
    pub dict: Dictionary,
    chunker: crate::onlp::Chunker,
    rules: Vec<Rule>,
    disambig: Vec<Disambig>,
    pub stats: Stats,
    disabled: HashSet<String>,
    /// Also run rules LanguageTool only uses at its "picky" level (extra style/typography advice).
    pub picky: bool,
}

fn gunzip(b: &[u8]) -> String {
    let mut s = String::new();
    flate2::read::GzDecoder::new(b).read_to_string(&mut s).expect("gzip");
    s
}

static RULES: &[u8] = include_bytes!("../data/rules.jsonl.gz");
static DISAMBIG: &[u8] = include_bytes!("../data/disambig.jsonl.gz");

impl Engine {
    /// Engine with the bundled English data. `include_off` also loads rules that are off by default.
    pub fn new(include_off: bool) -> Self {
        let dict = Dictionary::load();
        let rules_src = gunzip(RULES);
        let jrules = rules_src.lines().map(|l| serde_json::from_str::<JRule>(l).expect("rules.jsonl"));
        let dis_src = gunzip(DISAMBIG);
        let jdis = dis_src.lines().map(|l| serde_json::from_str::<JDisambig>(l).expect("disambig.jsonl"));
        let mut rc = RegexCache::default();
        let mut stats = Stats::default();
        let mut rules = vec![];
        // Rules of one group share their antipatterns: compile each distinct set once.
        let mut anti_cache: HashMap<String, std::sync::Arc<Vec<Vec<Elem>>>> = HashMap::new();
        for j in jrules {
            stats.rules_total += 1;
            if j.off && !include_off { stats.off_by_default += 1; continue; }
            let mut bump = |why: &str| *stats.unsupported.entry(why.to_string()).or_default() += 1;
            if j.filter.is_some() { bump("filter (Java code)"); continue; }
            let compiled = (|| -> Result<Rule, Unsupported> {
                let (elems, req) = match &j.pattern {
                    Some(p) => {
                        if p.iter().any(|t| t.unify.is_some()) { return Err(Unsupported("unify")); }
                        (p.iter().map(|t| compile_elem(t, j.cs, &mut rc)).collect::<Result<Vec<_>, _>>()?, requirements(p))
                    }
                    None => (vec![], vec![]),
                };
                let key = format!("{}{:?}", j.cs, j.anti);
                let anti = match anti_cache.get(&key) {
                    Some(a) => a.clone(),
                    None => {
                        let a = std::sync::Arc::new(j.anti.iter()
                            .map(|a| a.iter().map(|t| compile_elem(t, j.cs, &mut rc)).collect::<Result<Vec<_>, _>>())
                            .collect::<Result<Vec<_>, _>>()?);
                        anti_cache.insert(key, a.clone());
                        a
                    }
                };
                let regexp = match &j.regexp {
                    Some(r) => Some(rc.find(&r.re, !r.cs).ok_or(Unsupported("regex"))?),
                    None => None,
                };
                if elems.is_empty() && regexp.is_none() { return Err(Unsupported("empty")); }
                // Keep only what checking needs (examples and raw patterns stay out of memory).
                let mut slim = j.clone();
                slim.examples = vec![]; slim.anti = vec![]; slim.pattern = None;
                Ok(Rule { j: slim, elems, anti, regexp, req })
            })();
            match compiled {
                Ok(r) => rules.push(r),
                Err(Unsupported(why)) => bump(why),
            }
        }
        stats.rules_loaded = rules.len();
        let mut disambig = vec![];
        for j in jdis {
            let c = (|| -> Result<Disambig, Unsupported> {
                if j.pattern.iter().any(|t| t.unify.is_some()) || j.action == "unify" { return Err(Unsupported("unify")); }
                let elems = j.pattern.iter().map(|t| compile_elem(t, false, &mut rc)).collect::<Result<Vec<_>, _>>()?;
                let anti = j.anti.iter()
                    .map(|a| a.iter().map(|t| compile_elem(t, false, &mut rc)).collect::<Result<Vec<_>, _>>())
                    .collect::<Result<Vec<_>, _>>()?;
                let pos = match &j.pos { Some(p) => Some(rc.ascii_full(p).ok_or(Unsupported("regex"))?), None => None };
                Ok(Disambig { req: requirements(&j.pattern), j: j.clone(), elems, anti, pos })
            })();
            if let Ok(d) = c { disambig.push(d); }
        }
        stats.disambig_loaded = disambig.len();
        Engine { dict, chunker: crate::onlp::Chunker::load(), rules, disambig, stats, disabled: HashSet::new(), picky: false }
    }

    /// (rule id, sub-rule number) of every loaded rule.
    pub fn loaded(&self) -> HashSet<(String, usize)> {
        self.rules.iter().map(|r| (r.j.id.clone(), r.j.sub)).collect()
    }

    pub fn set_rule_enabled(&mut self, id: &str, on: bool) {
        if on { self.disabled.remove(id); } else { self.disabled.insert(id.to_string()); }
    }

    /// Tokenize, tag and disambiguate.
    pub fn analyze(&self, text: &str) -> Vec<Sentence> {
        let mut sents = analysis::analyze(&self.dict, Some(&self.chunker), text);
        for s in &mut sents { self.disambiguate(s); }
        sents
    }

    pub fn check(&self, text: &str) -> Vec<RuleMatch> { self.check_opts(text, self.picky) }

    /// Like `check`, choosing per call whether picky-only rules run.
    pub fn check_opts(&self, text: &str, picky: bool) -> Vec<RuleMatch> {
        let mut out = vec![];
        for s in self.analyze(text) {
            let words = word_set(&s.tokens);
            for r in &self.rules {
                if (r.j.picky && !picky) || self.disabled.contains(&r.j.id) || !satisfies(&r.req, &words) { continue; }
                self.apply_rule(r, &s, text, &mut out);
            }
        }
        // Within one rule group, the first sub-rule that matches wins over overlapping later ones.
        out.sort_by(|a, b| (a.rule_id.as_str(), a.start, a.sub).cmp(&(b.rule_id.as_str(), b.start, b.sub)));
        let mut kept: Vec<RuleMatch> = vec![];
        for m in out {
            let clash = kept.iter().any(|k| k.rule_id == m.rule_id && k.start < m.end && m.start < k.end);
            if !clash { kept.push(m); }
        }
        kept.sort_by_key(|m| (m.start, m.end));
        kept
    }

    // ------------------------------------------------------------ disambiguation

    fn disambiguate(&self, s: &mut Sentence) {
        for d in &self.disambig {
            let words = word_set(&s.tokens);
            if !satisfies(&d.req, &words) { continue; }
            let found = Matcher { elems: &d.elems, toks: &s.tokens }.find_all();
            if found.is_empty() { continue; }
            let blocked = anti_spans(&d.anti, &s.tokens);
            for caps in found {
                let (a, b) = mark_range(&caps, d.j.mark);
                if b <= a || overlaps(&blocked, span(&caps)) { continue; }
                for ti in a..b {
                    let ei = elem_of(&caps, ti);
                    let tok = &mut s.tokens[ti];
                    apply_disambig(d, ei.map(|e| &d.elems[e]), tok, ti - a);
                }
            }
        }
    }

    // ------------------------------------------------------------ rules

    fn apply_rule(&self, r: &Rule, s: &Sentence, text: &str, out: &mut Vec<RuleMatch>) {
        if let Some(rx) = &r.regexp {
            let sent = &text[s.start..s.end];
            let re = r.j.regexp.as_ref().unwrap();
            let Some(rx) = rx.get() else { return };
            for (a, b, groups) in regex_matches(rx, sent, re.mark) {
                let msg_ctx = |n: usize| groups.get(n).cloned().unwrap_or_default();
                let (message, suggestions) = render_regexp(&r.j, &msg_ctx);
                out.push(RuleMatch {
                    rule_id: r.j.id.clone(), sub: r.j.sub, category: r.j.cat.clone().unwrap_or_default(), message,
                    short: r.j.short.clone(), start: s.start + a, end: s.start + b, suggestions,
                });
            }
            return;
        }
        let found = Matcher { elems: &r.elems, toks: &s.tokens }.find_all();
        if found.is_empty() { return; }
        let blocked = anti_spans(&r.anti, &s.tokens);
        let mark = r.j.mark.unwrap_or([0, r.elems.len()]);
        for caps in found {
            if overlaps(&blocked, span(&caps)) { continue; }
            let (a, b) = mark_range(&caps, mark);
            if b <= a { continue; }
            let (a, b) = (a.max(1), b); // never mark the sentence-start token
            if b <= a { continue; }
            let start = s.tokens[a].start;
            let end = s.tokens[b - 1].end;
            if end <= start { continue; }
            let ctx = Ctx { toks: &s.tokens, caps: &caps, text, dict: &self.dict };
            let (message, mut suggestions) = render(&r.j.msg, &ctx);
            for sg in &r.j.sugg { suggestions.extend(render_suggestion(sg, &ctx)); }
            // LanguageTool capitalizes suggestions when the marked text starts with a capital.
            let first_upper = text[start..end].chars().next().map_or(false, |c| c.is_uppercase());
            if first_upper {
                for sg in &mut suggestions { *sg = upper_first(sg); }
            }
            let mut seen = HashSet::new();
            suggestions.retain(|x| seen.insert(x.clone()) && x != &text[start..end]);
            out.push(RuleMatch {
                rule_id: r.j.id.clone(), sub: r.j.sub, category: r.j.cat.clone().unwrap_or_default(), message,
                short: r.j.short.clone(), start, end, suggestions,
            });
        }
    }
}

// ---------------------------------------------------------------- helpers

fn word_set(toks: &[Token]) -> HashSet<String> {
    let mut w = HashSet::new();
    for t in toks {
        w.insert(t.lower.clone());
        for r in &t.readings { w.insert(format!("\u{1}{}", r.lemma_lower)); }
    }
    w
}

fn satisfies(req: &[Vec<String>], words: &HashSet<String>) -> bool {
    req.iter().all(|any| any.iter().any(|w| words.contains(w)))
}

fn span(caps: &Caps) -> (usize, usize) {
    let a = caps.iter().filter(|c| c.1 > c.0).map(|c| c.0).min().unwrap_or(0);
    let b = caps.iter().map(|c| c.1).max().unwrap_or(0);
    (a, b)
}

fn mark_range(caps: &Caps, mark: [usize; 2]) -> (usize, usize) {
    let [ms, me] = mark;
    let me = me.min(caps.len());
    if ms >= me { return (0, 0); }
    let inner: Vec<&(usize, usize)> = caps[ms..me].iter().collect();
    let a = inner.iter().filter(|c| c.1 > c.0).map(|c| c.0).min();
    let b = inner.iter().filter(|c| c.1 > c.0).map(|c| c.1).max();
    match (a, b) { (Some(a), Some(b)) => (a, b), _ => (0, 0) }
}

fn elem_of(caps: &Caps, ti: usize) -> Option<usize> {
    caps.iter().position(|c| c.0 <= ti && ti < c.1)
}

fn anti_spans(anti: &[Vec<Elem>], toks: &[Token]) -> Vec<(usize, usize)> {
    anti.iter().flat_map(|a| Matcher { elems: a, toks }.find_all().into_iter().map(|c| span(&c))).collect()
}

fn overlaps(blocked: &[(usize, usize)], s: (usize, usize)) -> bool {
    blocked.iter().any(|b| b.0 < s.1 && s.0 < b.1)
}

fn apply_disambig(d: &Disambig, elem: Option<&Elem>, tok: &mut Token, index_in_mark: usize) {
    let wd = d.j.wd.get(index_in_mark).or(d.j.wd.first());
    let wd_reading = |w: &JWd, tok: &Token| Reading {
        lemma: w.lemma.clone().unwrap_or_else(|| tok.text.clone()),
        lemma_lower: w.lemma.clone().unwrap_or_else(|| tok.text.clone()).to_lowercase(),
        tag: w.pos.clone().unwrap_or_default(),
    };
    match d.j.action.as_str() {
        "filter" | "filterall" => {
            let keep: Vec<Reading> = if d.j.action == "filterall" {
                match elem.and_then(|e| e.pos.as_ref()) {
                    Some(p) => tok.readings.iter().filter(|r| p.is_match(&r.tag)).cloned().collect(),
                    None => return,
                }
            } else if let Some(p) = &d.pos {
                tok.readings.iter().filter(|r| p.is_match(&r.tag)).cloned().collect()
            } else if let Some(w) = wd {
                tok.readings.iter().filter(|r| w.pos.as_deref().map_or(true, |p| r.tag == p)
                    && w.lemma.as_deref().map_or(true, |l| r.lemma == l)).cloned().collect()
            } else { return };
            if !keep.is_empty() {
                let end = tok.readings.iter().find(|r| r.tag == "SENT_END").cloned();
                tok.readings = keep;
                if let Some(e) = end { if !tok.readings.contains(&e) { tok.readings.push(e); } }
            }
        }
        "remove" => {
            if let Some(p) = &d.pos {
                tok.readings.retain(|r| !p.is_match(&r.tag));
            } else if let Some(w) = wd {
                tok.readings.retain(|r| !(w.pos.as_deref().map_or(true, |p| r.tag == p)
                    && w.lemma.as_deref().map_or(true, |l| r.lemma == l)));
            }
        }
        "add" => {
            if let Some(w) = wd { let r = wd_reading(w, tok); if !tok.readings.contains(&r) { tok.readings.push(r); } }
            else if let Some(p) = &d.j.pos {
                let r = Reading { lemma: tok.text.clone(), lemma_lower: tok.lower.clone(), tag: p.clone() };
                if !tok.readings.contains(&r) { tok.readings.push(r); }
            }
        }
        "replace" => {
            if let Some(w) = wd {
                let end = tok.readings.iter().find(|r| r.tag == "SENT_END").cloned();
                tok.readings = vec![wd_reading(w, tok)];
                if let Some(e) = end { tok.readings.push(e); }
            }
        }
        "immunize" => tok.immune_all = true,
        _ => {}
    }
}

// ---------------------------------------------------------------- messages & suggestions

struct Ctx<'a> {
    toks: &'a [Token],
    caps: &'a Caps,
    text: &'a str,
    dict: &'a Dictionary,
}

impl Ctx<'_> {
    /// Original text of pattern element `no` (1-based), with its spacing.
    fn elem_text(&self, no: usize) -> String {
        let Some(&(a, b)) = self.caps.get(no.wrapping_sub(1)) else { return String::new() };
        if b <= a { return String::new(); }
        self.text[self.toks[a].start..self.toks[b - 1].end].to_string()
    }
    fn elem_tokens(&self, no: usize) -> &[Token] {
        match self.caps.get(no.wrapping_sub(1)) { Some(&(a, b)) if b > a => &self.toks[a..b], _ => &[] }
    }
}

/// Replaces \1 … \9 with the matched element texts.
fn backrefs(s: &str, ctx: &Ctx) -> String {
    let mut out = String::new();
    let cs: Vec<char> = s.chars().collect();
    let mut i = 0;
    while i < cs.len() {
        if cs[i] == '\\' && i + 1 < cs.len() && cs[i + 1].is_ascii_digit() {
            let mut j = i + 1;
            while j < cs.len() && cs[j].is_ascii_digit() && j < i + 3 { j += 1; }
            let no: usize = cs[i + 1..j].iter().collect::<String>().parse().unwrap_or(0);
            out.push_str(&ctx.elem_text(no));
            i = j;
            continue;
        }
        out.push(cs[i]);
        i += 1;
    }
    out
}

fn upper_first(s: &str) -> String {
    let mut c = s.chars();
    match c.next() { Some(f) => f.to_uppercase().collect::<String>() + c.as_str(), None => String::new() }
}
fn lower_first(s: &str) -> String {
    let mut c = s.chars();
    match c.next() { Some(f) => f.to_lowercase().collect::<String>() + c.as_str(), None => String::new() }
}

/// Values of a <match> element (several when synthesis yields several forms).
fn render_match(m: &JMatch, ctx: &Ctx) -> Vec<String> {
    let orig = ctx.elem_text(m.no);
    let toks = ctx.elem_tokens(m.no);
    let mut values: Vec<String> = vec![];
    if let Some(pos) = &m.pos {
        // Synthesis: lemma of the matched token + target tag → word form(s).
        let mut rc = RegexCache::default();
        if let Some(tok) = toks.first() {
            for r in tok.readings.iter().filter(|r| !r.tag.starts_with("SENT")) {
                let forms = if let Some(rep) = &m.pos_replace {
                    match rc.full(pos, false) {
                        Some(rx) if rx.is_match(&r.tag) => {
                            let target = rx.replace_all(&r.tag, rep);
                            match rc.full(&target, false) {
                                Some(t) => ctx.dict.synthesize(&r.lemma, |tag| t.is_match(tag)),
                                None => vec![],
                            }
                        }
                        _ => vec![],
                    }
                } else if m.pos_re {
                    match rc.full(pos, false) { Some(rx) => ctx.dict.synthesize(&r.lemma, |t| rx.is_match(t)), None => vec![] }
                } else {
                    ctx.dict.synthesize(&r.lemma, |t| t == pos)
                };
                for f in forms { if !values.contains(&f) { values.push(f); } }
            }
        }
        // Clitics ("'ve", "'s") only replace clitics.
        if !orig.starts_with('\'') && !orig.starts_with('’') {
            values.retain(|v| !v.starts_with('\'') && !v.starts_with('’'));
        }
        if values.is_empty() { values.push(orig.clone()); }
    } else {
        values.push(orig.clone());
    }
    if let (Some(rm), Some(rr)) = (&m.re_match, &m.re_replace) {
        let mut rc = RegexCache::default();
        if let Some(rx) = rc.find(rm, false) {
            values = values.into_iter().map(|v| rx.replace_all(&v, rr)).collect();
        }
    }
    let orig_upper = orig.chars().next().map_or(false, |c| c.is_uppercase());
    values.into_iter().map(|v| match m.case.as_deref() {
        Some("startupper") => upper_first(&v),
        Some("startlower") => lower_first(&v),
        Some("allupper") => v.to_uppercase(),
        Some("alllower") => v.to_lowercase(),
        Some("preserve") => if orig_upper { upper_first(&v) } else { v },
        _ => v,
    }).collect()
}

/// Expands parts into all suggestion strings (cartesian product over multi-valued matches).
fn render_suggestion(parts: &[JPart], ctx: &Ctx) -> Vec<String> {
    let mut acc = vec![String::new()];
    for p in parts {
        let options: Vec<String> = match p {
            JPart::Text(t) => vec![backrefs(t, ctx)],
            JPart::Match { m } => render_match(m, ctx),
            JPart::Sugg { sugg } => render_suggestion(sugg, ctx),
        };
        acc = acc.iter().flat_map(|a| options.iter().map(move |o| format!("{a}{o}"))).take(12).collect();
    }
    acc.into_iter().map(|s| s.trim().to_string()).filter(|s| !s.is_empty() || parts.is_empty()).collect()
}

/// Message text (with suggestions in “quotes”) and the suggestions it contains.
fn render(parts: &[JPart], ctx: &Ctx) -> (String, Vec<String>) {
    let mut msg = String::new();
    let mut sugg = vec![];
    for p in parts {
        match p {
            JPart::Text(t) => msg.push_str(&backrefs(t, ctx)),
            JPart::Match { m } => msg.push_str(&render_match(m, ctx).first().cloned().unwrap_or_default()),
            JPart::Sugg { sugg: sp } => {
                let s = render_suggestion(sp, ctx);
                msg.push_str(&format!("“{}”", s.first().cloned().unwrap_or_default()));
                sugg.extend(s);
            }
        }
    }
    (msg.split_whitespace().collect::<Vec<_>>().join(" "), sugg)
}

fn regex_matches(rx: &Rx, s: &str, mark: usize) -> Vec<(usize, usize, Vec<String>)> {
    let mut out = vec![];
    match rx {
        Rx::Std(r) => for c in r.captures_iter(s) {
            let g = c.get(mark).or(c.get(0)).unwrap();
            out.push((g.start(), g.end(), (0..c.len()).map(|i| c.get(i).map_or(String::new(), |m| m.as_str().to_string())).collect()));
        },
        Rx::Bytes(r) => for c in r.captures_iter(s.as_bytes()) {
            let g = c.get(mark).or(c.get(0)).unwrap();
            out.push((g.start(), g.end(), (0..c.len()).map(|i| c.get(i).map_or(String::new(), |m| String::from_utf8_lossy(m.as_bytes()).into_owned())).collect()));
        },
        Rx::Lite(r) => for c in r.captures_iter(s) {
            let g = c.get(mark).or(c.get(0)).unwrap();
            out.push((g.start(), g.end(), (0..c.len()).map(|i| c.get(i).map_or(String::new(), |m| m.as_str().to_string())).collect()));
        },
        Rx::Fancy(r) => for c in r.captures_iter(s).flatten() {
            let g = c.get(mark).or(c.get(0)).unwrap();
            out.push((g.start(), g.end(), (0..c.len()).map(|i| c.get(i).map_or(String::new(), |m| m.as_str().to_string())).collect()));
        },
    }
    out
}

fn render_regexp(j: &JRule, group: &dyn Fn(usize) -> String) -> (String, Vec<String>) {
    let sub = |t: &str| -> String {
        let mut out = String::new();
        let cs: Vec<char> = t.chars().collect();
        let mut i = 0;
        while i < cs.len() {
            if cs[i] == '\\' && i + 1 < cs.len() && cs[i + 1].is_ascii_digit() {
                out.push_str(&group(cs[i + 1].to_digit(10).unwrap() as usize)); i += 2; continue;
            }
            out.push(cs[i]); i += 1;
        }
        out
    };
    let mut msg = String::new();
    let mut sugg = vec![];
    for p in &j.msg {
        match p {
            JPart::Text(t) => msg.push_str(&sub(t)),
            JPart::Sugg { sugg: sp } => {
                let s: String = sp.iter().map(|x| match x { JPart::Text(t) => sub(t), JPart::Match { m } => group(m.no), _ => String::new() }).collect();
                msg.push_str(&format!("“{s}”"));
                sugg.push(s);
            }
            JPart::Match { m } => msg.push_str(&group(m.no)),
        }
    }
    (msg, sugg)
}
