//! Memory per component: cargo run --release --example mem -- <dict|chunker|engine>
fn main() {
    let what = std::env::args().nth(1).unwrap_or_default();
    match what.as_str() {
        "dict" => { let d = lt_engine::dict::Dictionary::load(); println!("ready"); std::thread::sleep(std::time::Duration::from_secs(3)); std::hint::black_box(&d); }
        "chunker" => { let c = lt_engine::onlp::Chunker::load(); let t = c.tokenize("This is a test sentence."); let p = c.pos_tag(&t); std::hint::black_box(c.chunk(&t, &p)); println!("ready"); std::thread::sleep(std::time::Duration::from_secs(3)); std::hint::black_box(&c); }
        "none" => { println!("ready"); std::thread::sleep(std::time::Duration::from_secs(3)); }
        _ => {
            let e = lt_engine::Engine::new(false);
            let _ = e.check("This apples is not good. He go to school.");
            println!("ready"); 
            std::thread::sleep(std::time::Duration::from_secs(3));
            std::hint::black_box(&e);
        }
    }
}
