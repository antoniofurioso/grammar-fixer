//! Builds ready-to-use indexes from data/ at compile time, so the engine maps them from the
//! binary instead of building them in RAM at startup.
use std::io::{Read, Write};
use std::path::PathBuf;

fn gunzip(path: &str) -> Vec<u8> {
    let mut v = vec![];
    flate2::read::GzDecoder::new(std::fs::File::open(path).unwrap()).read_to_end(&mut v).unwrap();
    v
}

fn out(name: &str) -> PathBuf { PathBuf::from(std::env::var("OUT_DIR").unwrap()).join(name) }

fn main() {
    for f in ["data/dict.tsv.gz", "data/synth.tsv.gz", "data/opennlp/token.model.gz", "data/opennlp/pos.model.gz",
              "data/opennlp/chunker.model.gz"] {
        println!("cargo:rerun-if-changed={f}");
    }
    // ---- dictionary: form → (offset<<8 | count) into entries (u32 lemma id, u16 tag id)
    let s = String::from_utf8(gunzip("data/dict.tsv.gz")).unwrap();
    let mut lemmas: Vec<&str> = vec![];
    let mut tags: Vec<&str> = vec![];
    let mut lemma_ids = std::collections::HashMap::new();
    let mut tag_ids = std::collections::HashMap::new();
    let mut entries: Vec<u8> = vec![];
    let mut groups: std::collections::BTreeMap<&[u8], Vec<(u32, u16)>> = Default::default();
    for line in s.lines() {
        let mut p = line.split('\t');
        let (Some(form), Some(lemma), Some(tag)) = (p.next(), p.next(), p.next()) else { continue };
        let l = *lemma_ids.entry(lemma).or_insert_with(|| { lemmas.push(lemma); lemmas.len() as u32 - 1 });
        let t = *tag_ids.entry(tag).or_insert_with(|| { tags.push(tag); tags.len() as u16 - 1 });
        groups.entry(form.as_bytes()).or_default().push((l, t));
    }
    let mut b = fst::MapBuilder::memory();
    for (form, list) in &groups {
        let off = entries.len() / 6;
        for (l, t) in list { entries.extend(l.to_le_bytes()); entries.extend(t.to_le_bytes()); }
        b.insert(form, ((off as u64) << 8) | list.len() as u64).unwrap();
    }
    std::fs::write(out("dict.fst"), b.into_inner().unwrap()).unwrap();
    std::fs::write(out("dict.entries"), entries).unwrap();
    std::fs::write(out("dict.lemmas"), lemmas.join("\n")).unwrap();
    std::fs::write(out("dict.tags"), tags.join("\n")).unwrap();

    // ---- synthesis: set of "lemma\ttag\tform"
    let ss = String::from_utf8(gunzip("data/synth.tsv.gz")).unwrap();
    let mut keys: Vec<&str> = ss.lines().filter(|l| !l.is_empty()).collect();
    keys.sort_unstable_by(|a, b| a.as_bytes().cmp(b.as_bytes()));
    keys.dedup();
    std::fs::write(out("synth.fst"), fst::Set::from_iter(keys).unwrap().as_fst().as_bytes()).unwrap();

    // ---- maxent models: predicate → (offset<<16 | count) into params (u16 outcome, f64 weight)
    for name in ["token", "pos", "chunker"] {
        let b = gunzip(&format!("data/opennlp/{name}.model.gz"));
        let mut i = 4;
        let u32_ = |i: &mut usize| { let v = u32::from_le_bytes(b[*i..*i + 4].try_into().unwrap()); *i += 4; v as usize };
        let u16_ = |i: &mut usize| { let v = u16::from_le_bytes(b[*i..*i + 2].try_into().unwrap()); *i += 2; v as usize };
        let n_out = u32_(&mut i);
        let mut outcomes = vec![];
        for _ in 0..n_out { let n = u16_(&mut i); outcomes.push(String::from_utf8_lossy(&b[i..i + n]).into_owned()); i += n; }
        let n_pred = u32_(&mut i);
        let mut preds: Vec<(Vec<u8>, Vec<u8>)> = Vec::with_capacity(n_pred);
        for _ in 0..n_pred {
            let n = u16_(&mut i); let name = b[i..i + n].to_vec(); i += n;
            let k = u16_(&mut i);
            let p = b[i..i + k * 10].to_vec(); i += k * 10;
            preds.push((name, p));
        }
        preds.sort_by(|a, b| a.0.cmp(&b.0));
        preds.dedup_by(|a, b| a.0 == b.0);
        let mut params: Vec<u8> = vec![];
        let mut mb = fst::MapBuilder::memory();
        for (name, p) in &preds {
            let off = params.len() / 10;
            params.extend(p);
            mb.insert(name, ((off as u64) << 16) | (p.len() / 10) as u64).unwrap();
        }
        std::fs::write(out(&format!("{name}.fst")), mb.into_inner().unwrap()).unwrap();
        std::fs::write(out(&format!("{name}.params")), params).unwrap();
        std::fs::File::create(out(&format!("{name}.outcomes"))).unwrap().write_all(outcomes.join("\n").as_bytes()).unwrap();
    }
}
