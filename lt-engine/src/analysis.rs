//! Analyzed sentences: tokens with their readings (lemma + POS tag), like LanguageTool's AnalyzedSentence.

use crate::dict::Dictionary;
use crate::text;

#[derive(Debug, Clone, PartialEq)]
pub struct Reading {
    pub lemma: String,
    pub lemma_lower: String,
    pub tag: String,
}

#[derive(Debug, Clone)]
pub struct Token {
    pub text: String,
    pub lower: String,
    /// Byte offsets in the original text (the sentence-start token has start == end).
    pub start: usize,
    pub end: usize,
    pub space_before: bool,
    pub readings: Vec<Reading>,
    /// Immunized by a disambiguation rule: no grammar rule may match it.
    pub immune_all: bool,
    /// Chunk tags from the chunker ("B-NP-singular", "B-VP", "O"…).
    pub chunks: Vec<String>,
}

pub struct Sentence {
    pub start: usize,
    pub end: usize,
    pub tokens: Vec<Token>, // tokens[0] is SENT_START
}

fn reading(lemma: &str, tag: &str) -> Reading {
    Reading { lemma: lemma.to_string(), lemma_lower: lemma.to_lowercase(), tag: tag.to_string() }
}

fn tag_word(dict: &Dictionary, w: &str, next: Option<&str>) -> Vec<Reading> {
    let mut out: Vec<Reading> = dict.lookup(w).into_iter().map(|a| reading(&a.lemma, &a.tag)).collect();
    let lower = w.to_lowercase();
    if lower != w {
        // Capitalized or all-caps words also get the readings of their lowercase form.
        for a in dict.lookup(&lower) {
            let r = reading(&a.lemma, &a.tag);
            if !out.contains(&r) { out.push(r); }
        }
        // ALL CAPS → also try Capitalized ("NASA" stays, "PARIS" → "Paris").
        if w.chars().all(|c| !c.is_lowercase()) && w.chars().count() > 1 {
            let mut cs = lower.chars();
            let cap: String = cs.next().map(|f| f.to_uppercase().collect::<String>() + cs.as_str()).unwrap_or_default();
            for a in dict.lookup(&cap) {
                let r = reading(&a.lemma, &a.tag);
                if !out.contains(&r) { out.push(r); }
            }
        }
    }
    if out.is_empty() {
        // Contracted modals before n't: ca|n't, wo|n't, sha|n't.
        if next.map_or(false, |n| n.eq_ignore_ascii_case("n't") || n == "n’t") {
            match lower.as_str() {
                "ca" => out.push(reading("can", "MD")),
                "wo" => out.push(reading("will", "MD")),
                "sha" => out.push(reading("shall", "MD")),
                "ai" => { out.push(reading("be", "VBP")); out.push(reading("have", "VBP")); }
                _ => {}
            }
        }
        if out.is_empty() && !w.is_empty() && w.chars().all(|c| c.is_ascii_digit() || c == ',' || c == '.')
            && w.chars().any(|c| c.is_ascii_digit()) {
            out.push(reading(w, "CD"));
        }
    }
    if w == "’s" || w == "’re" || w == "n’t" || w == "’ll" || w == "’ve" || w == "’d" || w == "’m" {
        for a in dict.lookup(&w.replace('’', "'")) { out.push(reading(&a.lemma, &a.tag)); }
    }
    out
}

pub fn analyze(dict: &Dictionary, chunker: Option<&crate::onlp::Chunker>, text_: &str) -> Vec<Sentence> {
    let mut out = vec![];
    for (a, b) in text::sentences(text_) {
        let raw = text::tokenize(&text_[a..b], a);
        let mut tokens = Vec::with_capacity(raw.len() + 1);
        tokens.push(Token {
            text: String::new(), lower: String::new(), start: a, end: a, space_before: false,
            readings: vec![reading("", "SENT_START")], immune_all: false, chunks: vec![],
        });
        for (i, t) in raw.iter().enumerate() {
            let next = raw.get(i + 1).map(|x| x.text.as_str());
            let readings = tag_word(dict, &t.text, next);
            tokens.push(Token {
                lower: t.text.to_lowercase(), text: t.text.clone(), start: t.start, end: t.end,
                space_before: t.space_before, readings, immune_all: false, chunks: vec![],
            });
        }
        if tokens.len() > 1 {
            let last = tokens.last_mut().unwrap();
            last.readings.push(reading("", "SENT_END"));
        }
        // Chunking happens after tagging and before disambiguation, as in LanguageTool.
        if let Some(c) = chunker {
            let texts: Vec<&str> = tokens.iter().map(|t| t.text.as_str()).collect();
            let plural: Vec<bool> = tokens.iter().map(|t| t.readings.iter().any(|r| r.tag == "NNS")).collect();
            let chunks = c.chunk_tokens(&text_[a..b], &texts, &plural);
            for (t, ch) in tokens.iter_mut().zip(chunks) { t.chunks = ch; }
        }
        out.push(Sentence { start: a, end: b, tokens });
    }
    out
}
