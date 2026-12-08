//! Reads sentences on stdin and prints them corrected by lt-engine alone (one fix per sentence, repeat).
use std::io::BufRead;
fn main() {
    let e = lt_engine::Engine::new(false);
    for line in std::io::stdin().lock().lines() {
        let mut s = line.unwrap();
        let t = std::time::Instant::now();
        for _ in 0..6 {
            let m = e.check(&s);
            let Some(first) = m.iter().find(|m| !m.suggestions.is_empty()) else { break };
            s = format!("{}{}{}", &s[..first.start], first.suggestions[0], &s[first.end..]);
        }
        println!("{}\t{}", s, t.elapsed().as_micros());
    }
}
