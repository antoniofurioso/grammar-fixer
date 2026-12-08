//! Word-form dictionary: form → (lemma, POS tag) analyses, and synthesis (lemma + tag → forms).
//! Indexes are FSTs built at compile time (build.rs) and read straight from the binary.

use fst::{IntoStreamer, Map, Set, Streamer};

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Analysis {
    pub lemma: String,
    pub tag: String,
}

static INDEX: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/dict.fst"));
static ENTRIES: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/dict.entries"));
static LEMMAS: &str = include_str!(concat!(env!("OUT_DIR"), "/dict.lemmas"));
static TAGS: &str = include_str!(concat!(env!("OUT_DIR"), "/dict.tags"));
static SYNTH: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/synth.fst"));

pub struct Dictionary {
    index: Map<&'static [u8]>,
    synth: Set<&'static [u8]>,
    lemmas: Vec<&'static str>,
    tags: Vec<&'static str>,
}

impl Dictionary {
    pub fn load() -> Self {
        Dictionary {
            index: Map::new(INDEX).expect("dict fst"),
            synth: Set::new(SYNTH).expect("synth fst"),
            lemmas: LEMMAS.split('\n').collect(),
            tags: TAGS.split('\n').collect(),
        }
    }

    /// Exact (case-sensitive) lookup.
    pub fn lookup(&self, form: &str) -> Vec<Analysis> {
        let Some(v) = self.index.get(form) else { return vec![] };
        let (start, n) = ((v >> 8) as usize, (v & 0xff) as usize);
        (start..start + n).map(|k| {
            let e = &ENTRIES[k * 6..k * 6 + 6];
            let l = u32::from_le_bytes(e[..4].try_into().unwrap()) as usize;
            let t = u16::from_le_bytes(e[4..].try_into().unwrap()) as usize;
            Analysis { lemma: self.lemmas[l].to_string(), tag: self.tags[t].to_string() }
        }).collect()
    }

    pub fn contains(&self, form: &str) -> bool { self.index.contains_key(form) }

    /// Forms of `lemma` whose tag satisfies `tag_matches`.
    pub fn synthesize(&self, lemma: &str, tag_matches: impl Fn(&str) -> bool) -> Vec<String> {
        let prefix = format!("{lemma}\t");
        let mut upper = prefix.clone().into_bytes();
        *upper.last_mut().unwrap() += 1;
        let mut stream = self.synth.range().ge(prefix.as_bytes()).lt(&upper).into_stream();
        let mut out: Vec<String> = vec![];
        while let Some(k) = stream.next() {
            let k = String::from_utf8_lossy(k);
            let mut p = k.splitn(3, '\t');
            let (_, Some(tag), Some(form)) = (p.next(), p.next(), p.next()) else { continue };
            if tag_matches(tag) && !out.iter().any(|f| f == form) { out.push(form.to_string()); }
        }
        out
    }
}
