//! Rule data (as produced by tools/convert.py) and its compiled, matchable form.

use std::collections::HashMap;
use std::sync::Arc;

use serde::Deserialize;

// ------------------------------------------------------------------ JSON model

#[derive(Debug, Deserialize, Clone, Default)]
pub struct JToken {
    pub text: Option<String>,
    #[serde(default)] pub re: bool,
    #[serde(default)] pub infl: bool,
    pub pos: Option<String>,
    #[serde(default)] pub pos_re: bool,
    #[serde(default)] pub neg: bool,
    #[serde(default)] pub neg_pos: bool,
    pub cs: Option<bool>,
    pub space: Option<bool>,
    pub chunk: Option<String>,
    pub chunk_re: Option<String>,
    pub skip: Option<i32>,
    pub min: Option<i32>,
    pub max: Option<i32>,
    pub scope: Option<String>,
    #[serde(rename = "ref")] pub reference: Option<JMatch>,
    #[serde(default)] pub exc: Vec<JToken>,
    #[serde(rename = "and")] pub and_: Option<Vec<JToken>>,
    #[serde(rename = "or")] pub or_: Option<Vec<JToken>>,
    pub unify: Option<serde_json::Value>,
}

#[derive(Debug, Deserialize, Clone, Default)]
pub struct JMatch {
    pub no: usize,
    pub case: Option<String>,
    pub re_match: Option<String>,
    pub re_replace: Option<String>,
    pub pos: Option<String>,
    #[serde(default)] pub pos_re: bool,
    pub pos_replace: Option<String>,
    #[serde(default)] pub skipped: bool,
    pub text: Option<String>,
}

#[derive(Debug, Deserialize, Clone)]
#[serde(untagged)]
pub enum JPart {
    Text(String),
    Match { #[serde(rename = "match")] m: JMatch },
    Sugg { sugg: Vec<JPart> },
}

#[derive(Debug, Deserialize, Clone)]
pub struct JRegexp { pub re: String, pub mark: usize, pub cs: bool }

#[derive(Debug, Deserialize, Clone)]
pub struct JExample {
    #[serde(rename = "type")] pub kind: String,
    pub text: String,
    pub correction: Option<String>,
    pub marker: Option<[usize; 2]>,
}

#[derive(Debug, Deserialize, Clone)]
pub struct JRule {
    pub id: String,
    #[serde(default)] pub sub: usize,
    pub src: Option<String>,
    pub cat: Option<String>,
    pub name: Option<String>,
    #[serde(default)] pub off: bool,
    #[serde(default)] pub picky: bool,
    pub pattern: Option<Vec<JToken>>,
    pub mark: Option<[usize; 2]>,
    #[serde(default)] pub cs: bool,
    pub regexp: Option<JRegexp>,
    #[serde(default)] pub anti: Vec<Vec<JToken>>,
    #[serde(default)] pub msg: Vec<JPart>,
    #[serde(default)] pub sugg: Vec<Vec<JPart>>,
    pub short: Option<String>,
    pub filter: Option<serde_json::Value>,
    #[serde(default)] pub examples: Vec<JExample>,
}

#[derive(Debug, Deserialize, Clone)]
pub struct JDisambig {
    pub id: String,
    pub pattern: Vec<JToken>,
    pub mark: [usize; 2],
    #[serde(default)] pub anti: Vec<Vec<JToken>>,
    pub action: String,
    pub pos: Option<String>,
    #[serde(default)] pub wd: Vec<JWd>,
    #[serde(rename = "match")] pub m: Option<JMatch>,
}

#[derive(Debug, Deserialize, Clone)]
pub struct JWd { pub text: String, pub lemma: Option<String>, pub pos: Option<String> }

// ------------------------------------------------------------------ regex (Java → Rust)

#[derive(Debug, Clone)]
pub enum Rx { Std(regex::Regex), Fancy(Arc<fancy_regex::Regex>) }

impl Rx {
    pub fn is_match(&self, s: &str) -> bool {
        match self {
            Rx::Std(r) => r.is_match(s),
            Rx::Fancy(r) => r.is_match(s).unwrap_or(false),
        }
    }
    /// Replace all, with Java-style `$1` groups.
    pub fn replace_all(&self, s: &str, rep: &str) -> String {
        let rep = java_replacement(rep);
        match self {
            Rx::Std(r) => r.replace_all(s, rep.as_str()).into_owned(),
            Rx::Fancy(r) => r.replace_all(s, rep.as_str()).into_owned(),
        }
    }
}

fn java_replacement(r: &str) -> String {
    // $1 → ${1} (Rust would read "$1s" as group "1s"); \$ → $$
    let mut out = String::new();
    let cs: Vec<char> = r.chars().collect();
    let mut i = 0;
    while i < cs.len() {
        if cs[i] == '\\' && i + 1 < cs.len() { if cs[i + 1] == '$' { out.push_str("$$") } else { out.push(cs[i + 1]) } i += 2; continue; }
        if cs[i] == '$' && i + 1 < cs.len() && cs[i + 1].is_ascii_digit() {
            let mut j = i + 1; while j < cs.len() && cs[j].is_ascii_digit() { j += 1; }
            out.push_str(&format!("${{{}}}", cs[i + 1..j].iter().collect::<String>()));
            i = j; continue;
        }
        out.push(cs[i]); i += 1;
    }
    out
}

/// Java regex dialect → Rust: drop possessive quantifiers, \Q…\E quoting, Java-only classes.
fn java_to_rust(p: &str) -> String {
    let mut s = p.to_string();
    for (a, b) in [("*+", "*"), ("++", "+"), ("?+", "?"), ("}+", "}"),
                   ("\\p{javaLowerCase}", "\\p{Ll}"), ("\\p{javaUpperCase}", "\\p{Lu}"),
                   ("\\p{IsAlphabetic}", "\\p{Alphabetic}"), ("\\p{IsLatin}", "\\p{Latin}"),
                   ("\\p{IsDigit}", "\\p{Nd}"), ("\\p{Punct}", "\\p{P}"), ("\\p{Alpha}", "\\p{Alphabetic}"),
                   ("\\p{Lower}", "\\p{Ll}"), ("\\p{Upper}", "\\p{Lu}"), ("\\p{Alnum}", "[\\p{Alphabetic}\\p{Nd}]"),
                   ("\\p{IsPunctuation}", "\\p{P}"), ("\\p{L}\\p{M}", "\\p{L}\\p{M}")] {
        s = s.replace(a, b);
    }
    // \Q...\E
    while let Some(a) = s.find("\\Q") {
        let rest = &s[a + 2..];
        let (lit, tail) = match rest.find("\\E") { Some(e) => (&rest[..e], &rest[e + 2..]), None => (rest, "") };
        s = format!("{}{}{}", &s[..a], regex::escape(lit), tail);
    }
    s
}

#[derive(Default)]
pub struct RegexCache {
    cache: HashMap<String, Option<Rx>>,
    pub failed: usize,
}

impl RegexCache {
    /// Full-match regex. `ci` = case-insensitive.
    pub fn full(&mut self, p: &str, ci: bool) -> Option<Rx> {
        let src = format!("{}^(?:{})$", if ci { "(?i)" } else { "" }, java_to_rust(p));
        self.get(&src)
    }
    pub fn find(&mut self, p: &str, ci: bool) -> Option<Rx> {
        let src = format!("{}{}", if ci { "(?i)" } else { "" }, java_to_rust(p));
        self.get(&src)
    }
    fn get(&mut self, src: &str) -> Option<Rx> {
        if let Some(r) = self.cache.get(src) { return r.clone(); }
        let r = match regex::RegexBuilder::new(src).size_limit(1 << 24).build() {
            Ok(r) => Some(Rx::Std(r)),
            Err(_) => match fancy_regex::Regex::new(src) {
                Ok(r) => Some(Rx::Fancy(Arc::new(r))),
                Err(_) => { self.failed += 1; None }
            },
        };
        self.cache.insert(src.to_string(), r.clone());
        r
    }
}

// ------------------------------------------------------------------ compiled pattern

#[derive(Debug, Clone)]
pub enum TextTest { Any, Exact(String), Re(Rx) }

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Scope { Current, Previous, Next }

#[derive(Debug, Clone)]
pub struct Elem {
    pub text: TextTest,
    pub infl: bool,
    pub cs: bool,
    pub pos: Option<Rx>,
    pub neg: bool,
    pub neg_pos: bool,
    pub space: Option<bool>,
    pub skip: i32,
    pub min: usize,
    pub max: usize, // usize::MAX = unlimited
    pub scope: Scope,
    pub exc: Vec<Elem>,
    pub and: Vec<Elem>,
    pub or: Vec<Elem>,
    pub reference: Option<JMatch>,
    pub unify: Option<(usize, Vec<String>)>,
    /// Chunk tag test (exact or regex), e.g. "B-NP-singular", "E-NP.*".
    pub chunk: Option<Rx>,
}

pub struct Unsupported(pub &'static str);

pub fn compile_elem(t: &JToken, pattern_cs: bool, rc: &mut RegexCache) -> Result<Elem, Unsupported> {
    let chunk = match (&t.chunk, &t.chunk_re) {
        (Some(c), _) => Some(rc.full(&regex::escape(c), false).ok_or(Unsupported("regex"))?),
        (None, Some(c)) => Some(rc.full(c, false).ok_or(Unsupported("regex"))?),
        _ => None,
    };
    let cs = t.cs.unwrap_or(pattern_cs);
    let text = match t.text.as_deref() {
        None | Some("") => TextTest::Any,
        Some(x) if t.re => TextTest::Re(rc.full(x, !cs).ok_or(Unsupported("regex"))?),
        Some(x) => TextTest::Exact(if cs { x.to_string() } else { x.to_lowercase() }),
    };
    let pos = match t.pos.as_deref() {
        None => None,
        Some(p) if t.pos_re => Some(rc.full(p, false).ok_or(Unsupported("regex"))?),
        Some(p) => Some(rc.full(&regex::escape(p), false).ok_or(Unsupported("regex"))?),
    };
    let exc = t.exc.iter().map(|e| compile_elem(e, pattern_cs, rc)).collect::<Result<Vec<_>, _>>()?;
    let and = t.and_.as_deref().unwrap_or(&[]).iter().map(|e| compile_elem(e, pattern_cs, rc)).collect::<Result<Vec<_>, _>>()?;
    let or = t.or_.as_deref().unwrap_or(&[]).iter().map(|e| compile_elem(e, pattern_cs, rc)).collect::<Result<Vec<_>, _>>()?;
    let unify = match &t.unify {
        Some(v) => Some((v["group"].as_u64().unwrap_or(0) as usize,
                         v["features"].as_array().map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect()).unwrap_or_default())),
        None => None,
    };
    let min = t.min.unwrap_or(1).max(0) as usize;
    let max = match t.max { Some(-1) => usize::MAX, Some(m) => m.max(0) as usize, None => min.max(1) };
    Ok(Elem {
        text, infl: t.infl, cs, pos, neg: t.neg, neg_pos: t.neg_pos, space: t.space,
        skip: t.skip.unwrap_or(0), min, max: max.max(min),
        scope: match t.scope.as_deref() { Some("previous") => Scope::Previous, Some("next") => Scope::Next, _ => Scope::Current },
        exc, and, or, reference: t.reference.clone(), unify, chunk,
    })
}

/// Words a sentence must contain for this pattern to possibly match (any-of per clause).
pub fn requirements(p: &[JToken]) -> Vec<Vec<String>> {
    let mut req = vec![];
    for t in p {
        if t.min == Some(0) || t.neg || t.reference.is_some() || t.cs == Some(true) { continue; }
        let Some(text) = t.text.as_deref() else { continue };
        if text.is_empty() { continue; }
        let words: Option<Vec<String>> = if !t.re {
            Some(vec![text.to_lowercase()])
        } else if text.chars().all(|c| c.is_alphanumeric() || c == '|' || c == '\'' || c == ' ' || c == '-') && !text.contains(' ') {
            Some(text.split('|').map(|w| w.to_lowercase()).collect())
        } else { None };
        if let Some(w) = words {
            if w.iter().all(|x| !x.is_empty()) {
                req.push(w.into_iter().map(|x| if t.infl { format!("\u{1}{x}") } else { x }).collect());
            }
        }
    }
    req
}
