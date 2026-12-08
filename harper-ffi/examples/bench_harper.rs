// Reads sentences on stdin, prints Harper's fix_all for each (benchmark helper).
use std::io::BufRead;
fn main() {
    let mut e = harper_ffi::Engine::new(harper_core::Dialect::American);
    for line in std::io::stdin().lock().lines() {
        let line = line.unwrap();
        let t = std::time::Instant::now();
        let mut out = line.clone();
        for _ in 0..3 { let n = e.fix_all(&out); if n == out { break; } out = n; }
        println!("{}\t{}", out, t.elapsed().as_micros());
    }
}
