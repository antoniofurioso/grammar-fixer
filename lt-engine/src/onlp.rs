//! Rust port of the OpenNLP 1.5 maxent pipeline LanguageTool's English chunker uses
//! (tokenizer → POS tagger → chunker), plus LanguageTool's EnglishChunkFilter.
//! Models (Apache-2.0, OpenNLP) are converted by tools/convert.py.

use std::collections::HashMap;
use std::io::Read;

pub struct Gis {
    outcomes: Vec<String>,
    preds: HashMap<String, Vec<(u16, f64)>>,
}

fn gunzip(b: &[u8]) -> Vec<u8> {
    let mut v = vec![];
    flate2::read::GzDecoder::new(b).read_to_end(&mut v).expect("gzip");
    v
}

impl Gis {
    pub fn load(gz: &[u8]) -> Self {
        let b = gunzip(gz);
        assert_eq!(&b[..4], b"GIS1");
        let mut i = 4;
        let u32_ = |i: &mut usize| { let v = u32::from_le_bytes(b[*i..*i + 4].try_into().unwrap()); *i += 4; v as usize };
        let u16_ = |i: &mut usize| { let v = u16::from_le_bytes(b[*i..*i + 2].try_into().unwrap()); *i += 2; v as usize };
        let str_ = |i: &mut usize| { let n = u16_(i); let s = String::from_utf8_lossy(&b[*i..*i + n]).into_owned(); *i += n; s };
        let n_out = u32_(&mut i);
        let outcomes = (0..n_out).map(|_| str_(&mut i)).collect();
        let n_pred = u32_(&mut i);
        let mut preds = HashMap::with_capacity(n_pred);
        for _ in 0..n_pred {
            let name = str_(&mut i);
            let n = u16_(&mut i);
            let mut ps = Vec::with_capacity(n);
            for _ in 0..n {
                let oc = u16_(&mut i) as u16;
                let w = f64::from_le_bytes(b[i..i + 8].try_into().unwrap()); i += 8;
                ps.push((oc, w));
            }
            preds.insert(name, ps);
        }
        Gis { outcomes, preds }
    }

    /// Normalized outcome probabilities for the given context features.
    pub fn eval(&self, context: &[String]) -> Vec<f64> {
        let mut sums = vec![0.0f64; self.outcomes.len()];
        for c in context {
            if let Some(ps) = self.preds.get(c) {
                for &(o, w) in ps { sums[o as usize] += w; }
            }
        }
        let mut norm = 0.0;
        for s in &mut sums { *s = s.exp(); norm += *s; }
        for s in &mut sums { *s /= norm; }
        sums
    }

    pub fn outcome(&self, i: usize) -> &str { &self.outcomes[i] }
    fn best(&self, probs: &[f64]) -> usize {
        let mut b = 0;
        for i in 1..probs.len() { if probs[i] > probs[b] { b = i; } }
        b
    }
}

/// OpenNLP BeamSearch: keeps the `size` best partial sequences.
fn beam_search(
    n: usize, size: usize, model: &Gis,
    context: impl Fn(usize, &[&str]) -> Vec<String>,
    valid: impl Fn(usize, &[&str], &str) -> bool,
) -> Vec<String> {
    #[derive(Clone)]
    struct Seq { out: Vec<usize>, score: f64 }
    let mut prev = vec![Seq { out: vec![], score: 0.0 }];
    for i in 0..n {
        let mut next: Vec<Seq> = vec![];
        prev.sort_by(|a, b| b.score.partial_cmp(&a.score).unwrap());
        let sz = size.min(prev.len());
        for top in &prev[..sz] {
            let outs: Vec<&str> = top.out.iter().map(|&o| model.outcome(o)).collect();
            let scores = model.eval(&context(i, &outs));
            let mut sorted = scores.clone();
            sorted.sort_by(|a, b| a.partial_cmp(b).unwrap());
            let min = sorted[sorted.len().saturating_sub(size)];
            for (p, &sc) in scores.iter().enumerate() {
                if sc >= min && valid(i, &outs, model.outcome(p)) {
                    let mut o = top.out.clone(); o.push(p);
                    let s = top.score + sc.ln();
                    if s > -100000.0 { next.push(Seq { out: o, score: s }); }
                }
            }
            if next.is_empty() {
                for (p, &sc) in scores.iter().enumerate() {
                    if valid(i, &outs, model.outcome(p)) {
                        let mut o = top.out.clone(); o.push(p);
                        let s = top.score + sc.ln();
                        if s > -100000.0 { next.push(Seq { out: o, score: s }); }
                    }
                }
            }
        }
        next.sort_by(|a, b| b.score.partial_cmp(&a.score).unwrap());
        next.truncate(size);
        if next.is_empty() { break; }
        prev = next;
    }
    prev.sort_by(|a, b| b.score.partial_cmp(&a.score).unwrap());
    prev.first().map(|s| s.out.iter().map(|&o| model.outcome(o).to_string()).collect()).unwrap_or_default()
}

pub struct Chunker {
    tok: Gis,
    pos: Gis,
    chunk: Gis,
    tagdict: HashMap<String, Vec<String>>,
}

static TOK: &[u8] = include_bytes!("../data/opennlp/token.model.gz");
static POS: &[u8] = include_bytes!("../data/opennlp/pos.model.gz");
static CHUNK: &[u8] = include_bytes!("../data/opennlp/chunker.model.gz");
static TAGDICT: &[u8] = include_bytes!("../data/opennlp/tagdict.tsv.gz");

fn char_preds(key: &str, c: char, p: &mut Vec<String>) {
    p.push(format!("{key}={c}"));
    if c.is_alphabetic() {
        p.push(format!("{key}_alpha"));
        if c.is_uppercase() { p.push(format!("{key}_caps")); }
    } else if c.is_ascii_digit() || c.is_numeric() {
        p.push(format!("{key}_num"));
    } else if c.is_whitespace() {
        p.push(format!("{key}_ws"));
    } else if matches!(c, '.' | '?' | '!') {
        p.push(format!("{key}_eos"));
    } else if matches!(c, '`' | '"' | '\'') {
        p.push(format!("{key}_quote"));
    } else if matches!(c, '[' | '{' | '(') {
        p.push(format!("{key}_lp"));
    } else if matches!(c, ']' | '}' | ')') {
        p.push(format!("{key}_rp"));
    }
}

impl Chunker {
    pub fn load() -> Self {
        let td = String::from_utf8(gunzip(TAGDICT)).unwrap();
        let tagdict = td.lines().filter_map(|l| l.split_once('\t'))
            .map(|(w, t)| (w.to_string(), t.split(' ').map(String::from).collect())).collect();
        Chunker { tok: Gis::load(TOK), pos: Gis::load(POS), chunk: Gis::load(CHUNK), tagdict }
    }

    /// OpenNLP TokenizerME (alphanumeric optimization on).
    pub fn tokenize(&self, s: &str) -> Vec<String> {
        let mut out = vec![];
        for ws in s.split_whitespace() {
            let cs: Vec<char> = ws.chars().collect();
            if cs.len() < 2 || cs.iter().all(|c| c.is_ascii_alphanumeric()) { out.push(ws.to_string()); continue; }
            let mut start = 0;
            for j in 1..cs.len() {
                let mut p = vec![];
                let prefix: String = cs[..j].iter().collect();
                let suffix: String = cs[j..].iter().collect();
                p.push(format!("p={prefix}"));
                p.push(format!("s={suffix}"));
                char_preds("p1", cs[j - 1], &mut p);
                if j > 1 {
                    char_preds("p2", cs[j - 2], &mut p);
                    p.push(format!("p21={}{}", cs[j - 2], cs[j - 1]));
                } else {
                    p.push("p2=bok".into());
                }
                p.push(format!("p1f1={}{}", cs[j - 1], cs[j]));
                char_preds("f1", cs[j], &mut p);
                if j + 1 < cs.len() {
                    char_preds("f2", cs[j + 1], &mut p);
                    p.push(format!("f12={}{}", cs[j], cs[j + 1]));
                } else {
                    p.push("f2=bok".into());
                }
                if cs[0] == '&' && cs[cs.len() - 1] == ';' { p.push("cc".into()); }
                let probs = self.tok.eval(&p);
                if self.tok.outcome(self.tok.best(&probs)) == "T" {
                    out.push(cs[start..j].iter().collect());
                    start = j;
                }
            }
            out.push(cs[start..].iter().collect());
        }
        out
    }

    pub fn pos_tag(&self, toks: &[String]) -> Vec<String> {
        let ctx = |i: usize, tags: &[&str]| -> Vec<String> {
            let lex = &toks[i];
            let (mut next, mut nextnext) = ("*SE*".to_string(), None::<String>);
            if toks.len() > i + 1 {
                next = toks[i + 1].clone();
                nextnext = Some(if toks.len() > i + 2 { toks[i + 2].clone() } else { "*SE*".into() });
            }
            let (mut prev, mut prevprev, mut tagprev, mut tagprevprev) = ("*SB*".to_string(), None::<String>, None::<&str>, None::<&str>);
            if i >= 1 {
                prev = toks[i - 1].clone();
                tagprev = Some(tags[i - 1]);
                if i >= 2 { prevprev = Some(toks[i - 2].clone()); tagprevprev = Some(tags[i - 2]); }
                else { prevprev = Some("*SB*".into()); }
            }
            let mut e = vec!["default".to_string(), format!("w={lex}")];
            let cs: Vec<char> = lex.chars().collect();
            for k in 0..4 { e.push(format!("suf={}", cs[cs.len().saturating_sub(k + 1)..].iter().collect::<String>())); }
            for k in 0..4 { e.push(format!("pre={}", cs[..(k + 1).min(cs.len())].iter().collect::<String>())); }
            if lex.contains('-') { e.push("h".into()); }
            if cs.iter().any(|c| c.is_ascii_uppercase()) { e.push("c".into()); }
            if cs.iter().any(|c| c.is_ascii_digit()) { e.push("d".into()); }
            e.push(format!("p={prev}"));
            if let Some(t) = tagprev { e.push(format!("t={t}")); }
            if let Some(pp) = &prevprev {
                e.push(format!("pp={pp}"));
                if let (Some(t2), Some(t1)) = (tagprevprev, tagprev) { e.push(format!("t2={t2},{t1}")); }
            }
            e.push(format!("n={next}"));
            if let Some(nn) = &nextnext { e.push(format!("nn={nn}")); }
            e
        };
        let valid = |i: usize, _: &[&str], o: &str| match self.tagdict.get(&toks[i]) {
            Some(tags) => tags.iter().any(|t| t == o),
            None => true,
        };
        beam_search(toks.len(), 3, &self.pos, ctx, valid)
    }

    pub fn chunk(&self, toks: &[String], tags: &[String]) -> Vec<String> {
        let n = toks.len();
        let ctx = |i: usize, preds: &[&str]| -> Vec<String> {
            let (w_2, t_2, p_2) = if i < 2 { ("w_2=bos".to_string(), "t_2=bos".to_string(), "p_2=bos".to_string()) }
                else { (format!("w_2={}", toks[i - 2]), format!("t_2={}", tags[i - 2]), format!("p_2{}", preds[i - 2])) };
            let (w_1, t_1, p_1) = if i < 1 { ("w_1=bos".to_string(), "t_1=bos".to_string(), "p_1=bos".to_string()) }
                else { (format!("w_1={}", toks[i - 1]), format!("t_1={}", tags[i - 1]), format!("p_1={}", preds[i - 1])) };
            let w0 = format!("w0={}", toks[i]);
            let t0 = format!("t0={}", tags[i]);
            let (w1, t1) = if i + 1 >= n { ("w1=eos".to_string(), "t1=eos".to_string()) } else { (format!("w1={}", toks[i + 1]), format!("t1={}", tags[i + 1])) };
            let (w2, t2) = if i + 2 >= n { ("w2=eos".to_string(), "t2=eos".to_string()) } else { (format!("w2={}", toks[i + 2]), format!("t2={}", tags[i + 2])) };
            vec![
                w_2.clone(), w_1.clone(), w0.clone(), w1.clone(), w2.clone(), format!("{w_1}{w0}"), format!("{w0}{w1}"),
                t_2.clone(), t_1.clone(), t0.clone(), t1.clone(), t2.clone(), format!("{t_2}{t_1}"), format!("{t_1}{t0}"),
                format!("{t0}{t1}"), format!("{t1}{t2}"), format!("{t_2}{t_1}{t0}"), format!("{t_1}{t0}{t1}"), format!("{t0}{t1}{t2}"),
                p_2.clone(), p_1.clone(), format!("{p_2}{p_1}"),
                format!("{p_1}{t_2}"), format!("{p_1}{t_1}"), format!("{p_1}{t0}"), format!("{p_1}{t1}"), format!("{p_1}{t2}"),
                format!("{p_1}{t_2}{t_1}"), format!("{p_1}{t_1}{t0}"), format!("{p_1}{t0}{t1}"), format!("{p_1}{t1}{t2}"),
                format!("{p_1}{t_2}{t_1}{t0}"), format!("{p_1}{t_1}{t0}{t1}"), format!("{p_1}{t0}{t1}{t2}"),
                format!("{p_1}{w_2}"), format!("{p_1}{w_1}"), format!("{p_1}{w0}"), format!("{p_1}{w1}"), format!("{p_1}{w2}"),
                format!("{p_1}{w_1}{w0}"), format!("{p_1}{w0}{w1}"),
            ]
        };
        let valid = |_: usize, prev: &[&str], o: &str| {
            if let Some(rest) = o.strip_prefix("I-") {
                match prev.last() {
                    None => false,
                    Some(&"O") => false,
                    Some(p) => p.get(2..) == Some(rest),
                }
            } else { true }
        };
        beam_search(n, 10, &self.chunk, ctx, valid)
    }

    /// Chunk tags for LanguageTool tokens (`texts` = token texts without whitespace tokens;
    /// `plural[i]` = token i has an NNS reading). Mirrors EnglishChunker + EnglishChunkFilter.
    pub fn chunk_tokens(&self, sentence: &str, texts: &[&str], plural: &[bool]) -> Vec<Vec<String>> {
        let toks = self.tokenize(&sentence.replace('’', "'"));
        if toks.is_empty() { return vec![vec![]; texts.len()]; }
        let tags = self.pos_tag(&toks);
        let chunks = self.chunk(&toks, &tags);
        // Map OpenNLP tokens to ours by position in the whitespace-free text (exact spans only).
        let mut ours = HashMap::new();
        let mut pos = 0;
        for (i, t) in texts.iter().enumerate() {
            let len = t.chars().count();
            if len == 0 { continue; }
            ours.insert((pos, pos + len), i);
            pos += len;
        }
        let mut mapped: Vec<(Option<usize>, String)> = vec![];
        let mut p = 0;
        for (t, c) in toks.iter().zip(&chunks) {
            let len = t.chars().count();
            mapped.push((ours.get(&(p, p + len)).copied(), c.clone()));
            p += len;
        }
        // EnglishChunkFilter: B-NP/I-NP → B-NP-singular / I-NP-plural / E-NP-…
        let is_b = |k: usize| mapped[k].1 == "B-NP";
        let is_i = |k: usize| mapped[k].1 == "I-NP";
        let is_end = |k: usize| k + 1 >= mapped.len() || !is_i(k + 1);
        let has_nns = |k: usize| mapped[k].0.map_or(false, |o| plural[o]);
        let chunk_plural = |start: usize| {
            let mut pl = false;
            for k in start..mapped.len() {
                if !is_b(k) && !is_i(k) { break; }
                if has_nns(k) { pl = true; }
            }
            pl
        };
        let end_singular = |k0: usize| {
            for j in k0..mapped.len() { if is_end(j) { return !chunk_plural(j); } }
            false
        };
        let mut out = vec![vec![]; texts.len()];
        let mut current: Option<&str> = None;
        for k in 0..mapped.len() {
            let mut tags: Vec<String> = vec![];
            if is_b(k) {
                if !chunk_plural(k) || end_singular(k) { tags.push("B-NP-singular".into()); current = Some("NP-singular"); }
                else { tags.push("B-NP-plural".into()); current = Some("NP-plural"); }
            }
            if let Some(c) = current { if is_end(k) { tags.push(format!("E-{c}")); current = None; } }
            if let Some(c) = current { if is_i(k) { tags.push(format!("I-{c}")); } }
            if tags.is_empty() { tags.push(mapped[k].1.clone()); }
            if let Some(o) = mapped[k].0 { out[o] = tags; }
        }
        out
    }
}
