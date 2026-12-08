//! Prints tokens, readings and rule matches for each line on stdin (debugging).
use std::io::BufRead;
fn main() {
    let e = lt_engine::Engine::new(false);
    let verbose = std::env::args().any(|a| a == "-v");
    for line in std::io::stdin().lock().lines() {
        let s = line.unwrap();
        println!("== {s}");
        if verbose {
            for sent in e.analyze(&s) {
                for t in &sent.tokens {
                    let r: Vec<String> = t.readings.iter().map(|r| format!("{}/{}", r.lemma, r.tag)).collect();
                    print!("{}[{}|{}]{} ", t.text, r.join(","), t.chunks.join("+"), if t.immune_all { "!" } else { "" });
                }
                println!();
            }
        }
        for m in e.check(&s) {
            println!("  {}#{} [{}] {:?} → {:?}  ({})", m.rule_id, m.sub, m.category, &s[m.start..m.end], m.suggestions, m.message);
        }
    }
}
