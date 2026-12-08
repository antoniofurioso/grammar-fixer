//! Compares our OpenNLP port with the Java reference (tokens, POS tags, chunks per sentence).
use std::io::BufRead;
fn main() {
    let c = lt_engine::onlp::Chunker::load();
    let (mut n, mut tok_ok, mut pos_ok, mut chunk_ok) = (0, 0, 0, 0);
    let path = std::env::args().nth(1).expect("ref.tsv");
    let t0 = std::time::Instant::now();
    let mut shown = 0;
    for line in std::io::BufReader::new(std::fs::File::open(path).unwrap()).lines() {
        let line = line.unwrap();
        let f: Vec<&str> = line.split('\t').collect();
        if f.len() < 3 { continue; }
        n += 1;
        let sent = f[0].to_string(); // reference tokens joined by spaces → re-tokenize the same string
        let toks = c.tokenize(&sent);
        let want_t: Vec<&str> = f[0].split(' ').collect();
        if toks == want_t { tok_ok += 1; }
        let want_toks: Vec<String> = want_t.iter().map(|s| s.to_string()).collect();
        let tags = c.pos_tag(&want_toks);
        if tags.join(" ") == f[1] { pos_ok += 1; } else if shown < 5 { shown += 1; println!("POS ✗ {}\n   want {}\n   got  {}", f[0], f[1], tags.join(" ")); }
        let want_tags: Vec<String> = f[1].split(' ').map(String::from).collect();
        let ch = c.chunk(&want_toks, &want_tags);
        if ch.join(" ") == f[2] { chunk_ok += 1; }
    }
    println!("{n} sentences | tokenizer {:.1}% | POS {:.1}% | chunks {:.1}% | {:.0} ms",
             tok_ok as f64 * 100.0 / n as f64, pos_ok as f64 * 100.0 / n as f64, chunk_ok as f64 * 100.0 / n as f64,
             t0.elapsed().as_secs_f64() * 1000.0);
}
