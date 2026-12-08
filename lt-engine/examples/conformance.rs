//! Scorecard: runs LanguageTool's own example sentences through lt-engine.
//! cargo run --release --example conformance [-- --failures RULE_ID]
use std::collections::HashMap;
use std::io::Read;
use std::time::Instant;

use lt_engine::{rules::JRule, Engine};

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let show = args.iter().position(|a| a == "--failures").and_then(|i| args.get(i + 1)).cloned();
    let t0 = Instant::now();
    let mut engine = Engine::new(false);
    engine.picky = true; // test every rule against its own examples
    let load = t0.elapsed();
    let mut s = String::new();
    flate2::read::GzDecoder::new(&include_bytes!("../data/rules.jsonl.gz")[..]).read_to_string(&mut s).unwrap();
    let rules: Vec<JRule> = s.lines().map(|l| serde_json::from_str(l).unwrap()).collect();
    let loaded = engine.loaded();

    let (mut inc_total, mut inc_found, mut sugg_total, mut sugg_ok) = (0, 0, 0, 0);
    let (mut cor_total, mut cor_ok) = (0, 0);
    let (mut rules_tested, mut rules_pass) = (0, 0);
    let mut sentences = 0usize;
    let t1 = Instant::now();
    let mut fail_by_rule: HashMap<String, usize> = HashMap::new();
    for r in rules.iter().filter(|r| !r.off && loaded.contains(&(r.id.clone(), r.sub))) {
        if r.examples.is_empty() { continue; }
        rules_tested += 1;
        let mut all_ok = true;
        for ex in &r.examples {
            sentences += 1;
            let found = engine.check(&ex.text);
            let mine: Vec<_> = found.iter().filter(|m| m.rule_id == r.id).collect();
            match ex.kind.as_str() {
                "incorrect" => {
                    inc_total += 1;
                    // marker is in characters; convert to bytes
                    let to_b = |c: usize| ex.text.char_indices().nth(c).map(|x| x.0).unwrap_or(ex.text.len());
                    let (a, b) = ex.marker.map(|m| (to_b(m[0]), to_b(m[1]))).unwrap_or((0, 0));
                    let hit = mine.iter().find(|m| m.start == a && m.end == b);
                    if hit.is_some() { inc_found += 1 } else { all_ok = false }
                    if let (Some(h), Some(corr)) = (hit, &ex.correction) {
                        if !corr.is_empty() {
                            sugg_total += 1;
                            let first = corr.split('|').next().unwrap_or("");
                            if h.suggestions.iter().any(|x| x == first) { sugg_ok += 1 } else { all_ok = false }
                        }
                    }
                    if hit.is_none() && show.as_deref() == Some(&r.id) {
                        println!("MISS  {} [{}..{}] got {:?}", ex.text, a, b, mine.iter().map(|m| (m.start, m.end, &m.suggestions)).collect::<Vec<_>>());
                    }
                }
                "correct" => {
                    cor_total += 1;
                    if mine.is_empty() { cor_ok += 1 } else {
                        all_ok = false;
                        if show.as_deref() == Some(&r.id) { println!("FALSE {}  {:?}", ex.text, mine[0].suggestions); }
                    }
                }
                _ => {}
            }
        }
        if all_ok { rules_pass += 1 } else { *fail_by_rule.entry(r.id.clone()).or_default() += 1 }
    }
    let dt = t1.elapsed();
    let st = &engine.stats;
    println!("Load: {:.0} ms | rules: {} total, {} off by default, {} loaded, disambiguation rules: {}",
             load.as_secs_f64() * 1000.0, st.rules_total, st.off_by_default, st.rules_loaded, st.disambig_loaded);
    let mut un: Vec<_> = st.unsupported.iter().collect(); un.sort_by(|a, b| b.1.cmp(a.1));
    println!("Not supported yet: {:?}", un);
    println!("Rules with examples tested: {rules_tested}, all examples right: {rules_pass} ({:.1}%)", rules_pass as f64 * 100.0 / rules_tested as f64);
    println!("Incorrect examples flagged at the right spot: {inc_found}/{inc_total} ({:.1}%)", inc_found as f64 * 100.0 / inc_total as f64);
    println!("  …with the expected first suggestion: {sugg_ok}/{sugg_total} ({:.1}%)", sugg_ok as f64 * 100.0 / sugg_total.max(1) as f64);
    println!("Correct examples left alone: {cor_ok}/{cor_total} ({:.1}%)", cor_ok as f64 * 100.0 / cor_total as f64);
    println!("Speed: {sentences} sentences in {:.0} ms ({:.2} ms/sentence)", dt.as_secs_f64() * 1000.0, dt.as_secs_f64() * 1000.0 / sentences as f64);
    let mut worst: Vec<_> = fail_by_rule.into_iter().collect(); worst.sort_by(|a, b| b.1.cmp(&a.1));
    println!("Most failing rule groups: {:?}", &worst[..worst.len().min(15)]);
}
