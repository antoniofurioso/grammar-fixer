//! Word-form dictionary: form → (lemma, POS tag) analyses, and the reverse (lemma + tag → forms).

use std::collections::HashMap;
use std::io::Read;

use fst::Map;

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Analysis {
    pub lemma: String,
    pub tag: String,
}

pub struct Dictionary {
    index: Map<Vec<u8>>,               // form → (offset << 8) | count into `entries`
    entries: Vec<(u32, u16)>,          // (lemma id, tag id)
    lemmas: Vec<String>,
    tags: Vec<String>,
    synth: HashMap<u32, Vec<(u16, u32)>>, // lemma id → (tag id, form id)
    forms: Vec<String>,
    lemma_index: HashMap<String, u32>,
    synth_by_lemma: HashMap<String, Vec<(String, String)>>,
}

impl Dictionary {
    /// Replaces synthesis data with LanguageTool's synthesis dictionary (lemma, tag, form).
    pub fn load_synth(&mut self, gz: &[u8]) {
        let mut s = String::new();
        flate2::read::GzDecoder::new(gz).read_to_string(&mut s).expect("synth.tsv.gz");
        self.synth_by_lemma.clear();
        for line in s.lines() {
            let mut p = line.split('\t');
            if let (Some(l), Some(t), Some(f)) = (p.next(), p.next(), p.next()) {
                self.synth_by_lemma.entry(l.to_string()).or_default().push((t.to_string(), f.to_string()));
            }
        }
    }

    pub fn from_gz(gz: &[u8]) -> Self {
        let mut s = String::new();
        flate2::read::GzDecoder::new(gz).read_to_string(&mut s).expect("dict.tsv.gz");
        let mut lemma_ids: HashMap<&str, u32> = HashMap::new();
        let mut tag_ids: HashMap<&str, u16> = HashMap::new();
        let (mut lemmas, mut tags, mut forms) = (Vec::new(), Vec::new(), Vec::new());
        let mut entries = Vec::new();
        let mut keys: Vec<(String, u64)> = Vec::new();
        let mut synth: HashMap<u32, Vec<(u16, u32)>> = HashMap::new();
        let mut cur_form: Option<&str> = None;
        let mut start = 0usize;
        for line in s.lines() {
            let mut p = line.split('\t');
            let (Some(form), Some(lemma), Some(tag)) = (p.next(), p.next(), p.next()) else { continue };
            if cur_form != Some(form) {
                if let Some(f) = cur_form {
                    keys.push((f.to_string(), ((start as u64) << 8) | (entries.len() - start) as u64));
                }
                cur_form = Some(form);
                start = entries.len();
                forms.push(form.to_string());
            }
            let l = *lemma_ids.entry(lemma).or_insert_with(|| { lemmas.push(lemma.to_string()); (lemmas.len() - 1) as u32 });
            let t = *tag_ids.entry(tag).or_insert_with(|| { tags.push(tag.to_string()); (tags.len() - 1) as u16 });
            entries.push((l, t));
            synth.entry(l).or_default().push((t, (forms.len() - 1) as u32));
        }
        if let Some(f) = cur_form {
            keys.push((f.to_string(), ((start as u64) << 8) | (entries.len() - start) as u64));
        }
        // Input is sorted by form as UTF-8 bytes? Sort to be safe (fst needs byte order).
        keys.sort_by(|a, b| a.0.as_bytes().cmp(b.0.as_bytes()));
        keys.dedup_by(|a, b| a.0 == b.0);
        let index = Map::from_iter(keys.into_iter()).expect("fst");
        let lemma_index = lemma_ids.into_iter().map(|(k, v)| (k.to_string(), v)).collect();
        Dictionary { index, entries, lemmas, tags, synth, forms, lemma_index, synth_by_lemma: HashMap::new() }
    }

    /// Exact (case-sensitive) lookup.
    pub fn lookup(&self, form: &str) -> Vec<Analysis> {
        match self.index.get(form) {
            None => vec![],
            Some(v) => {
                let (start, n) = ((v >> 8) as usize, (v & 0xff) as usize);
                self.entries[start..start + n]
                    .iter()
                    .map(|&(l, t)| Analysis { lemma: self.lemmas[l as usize].clone(), tag: self.tags[t as usize].clone() })
                    .collect()
            }
        }
    }

    pub fn contains(&self, form: &str) -> bool { self.index.contains_key(form) }

    /// Forms of `lemma` whose tag matches `tag_matches`.
    pub fn synthesize(&self, lemma: &str, tag_matches: impl Fn(&str) -> bool) -> Vec<String> {
        if !self.synth_by_lemma.is_empty() {
            let mut out: Vec<String> = vec![];
            for (t, f) in self.synth_by_lemma.get(lemma).into_iter().flatten() {
                if tag_matches(t) && !out.contains(f) { out.push(f.clone()); }
            }
            return out;
        }
        let Some(&l) = self.lemma_index.get(lemma) else { return vec![] };
        let mut out: Vec<String> = self.synth.get(&(l as u32)).into_iter().flatten()
            .filter(|(t, _)| tag_matches(&self.tags[*t as usize]))
            .map(|(_, f)| self.forms[*f as usize].clone())
            .collect();
        out.dedup();
        out
    }
}
