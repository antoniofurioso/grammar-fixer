use harper_ffi::*;
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::time::{Duration, Instant};

fn eng() -> Engine {
    Engine::new(harper_core::Dialect::American)
}

fn slice16(t: &str, s: usize, e: usize) -> String {
    let u: Vec<u16> = t.encode_utf16().collect();
    assert!(s <= e && e <= u.len(), "range {s}..{e} out of {} for {t:?}", u.len());
    String::from_utf16(&u[s..e]).expect("slice splits a surrogate pair")
}

fn check_ranges(t: &str, lints: &[LintOut]) {
    let n = t.encode_utf16().count();
    for l in lints {
        assert!(l.start <= l.end && l.end <= n, "bad range {l:?} in {t:?}");
        let _ = slice16(t, l.start, l.end);
    }
    for w in lints.windows(2) {
        assert!(w[0].start <= w[1].start, "unsorted");
    }
}

unsafe fn take(p: *mut c_char) -> Option<String> {
    if p.is_null() {
        return None;
    }
    let s = unsafe { CStr::from_ptr(p) }.to_str().unwrap().to_string();
    unsafe { harper_string_free(p) };
    Some(s)
}

fn c(s: &str) -> CString {
    CString::new(s).unwrap()
}

// ---- multibyte / UTF-16 ----

#[test]
fn utf16_accents_before_error() {
    let t = "Café résumé naïve. This is an test.";
    let mut e = eng();
    let l = e.lint(t);
    check_ranges(t, &l);
    let x = l.iter().find(|l| l.suggestion.as_deref() == Some("a")).expect("article lint");
    assert_eq!(slice16(t, x.start, x.end), "an");
}

#[test]
fn utf16_cjk_before_error() {
    let t = "你好世界。これは日本語です。 This is an test.";
    let mut e = eng();
    let l = e.lint(t);
    check_ranges(t, &l);
    let x = l.iter().find(|l| l.suggestion.as_deref() == Some("a")).expect("article lint");
    assert_eq!(slice16(t, x.start, x.end), "an");
}

#[test]
fn utf16_emoji_zwj_and_flags() {
    let t = "👨‍👩‍👧‍👦 🇮🇹 😀😀😀 This is an test.";
    let mut e = eng();
    let l = e.lint(t);
    check_ranges(t, &l);
    let x = l.iter().find(|l| l.suggestion.as_deref() == Some("a")).expect("article lint");
    assert_eq!(slice16(t, x.start, x.end), "an");
}

#[test]
fn utf16_combining_marks() {
    // decomposed e + U+0301
    let t = "Cafe\u{301} is nice. This is an test.";
    let mut e = eng();
    let l = e.lint(t);
    check_ranges(t, &l);
    let x = l.iter().find(|l| l.suggestion.as_deref() == Some("a")).expect("article lint");
    assert_eq!(slice16(t, x.start, x.end), "an");
}

#[test]
fn utf16_misspelling_word_slice_with_emoji_between() {
    let t = "😀 I recieved 🎉 the package 😀 teh end.";
    let mut e = eng();
    let l = e.lint(t);
    check_ranges(t, &l);
    let sp: Vec<_> = l.iter().filter(|l| l.kind == "Spelling" || l.kind == "Typo").map(|l| slice16(t, l.start, l.end)).collect();
    assert!(sp.contains(&"recieved".to_string()), "{sp:?}");
    assert!(sp.contains(&"teh".to_string()), "{sp:?}");
}

#[test]
fn multibyte_only_no_panic() {
    for t in ["日本語", "😀😀😀", "é", "\u{301}", "👨‍👩‍👧‍👦", "٣٤٥ مرحبا", "Привет мир. This is an test."] {
        let mut e = eng();
        let l = e.lint(t);
        check_ranges(t, &l);
        let _ = e.fix_all(t);
    }
}

#[test]
fn fix_all_preserves_multibyte() {
    let mut e = eng();
    let out = e.fix_all("😀 café 日本語 This is an test.");
    assert!(out.starts_with("😀 café 日本語"), "{out}");
    assert!(out.contains("a test"), "{out}");
}

// ---- fix_all ----

#[test]
fn fix_all_many_errors() {
    let mut e = eng();
    let out = e.fix_all("This is an test. I has a apple. I recieved teh package.");
    assert!(out.contains("a test"), "{out}");
    assert!(out.contains("an apple"), "{out}");
    assert!(out.contains("received"), "{out}");
    assert!(!out.contains("teh "), "{out}");
}

#[test]
fn fix_all_multiline_paragraphs() {
    let t = "This is an test.\n\nI has a apple.\r\nThird\tline with recieved.\n";
    let mut e = eng();
    let l = e.lint(t);
    check_ranges(t, &l);
    let out = e.fix_all(t);
    assert!(out.contains("a test"), "{out}");
    assert!(out.contains("an apple"), "{out}");
    assert!(out.contains("received"), "{out}");
    assert_eq!(out.matches('\n').count(), t.matches('\n').count(), "newline count changed: {out:?}");
    assert!(out.contains("\n\n"), "{out:?}");
    assert!(out.ends_with('\n'), "{out:?}");
}

#[test]
fn fix_all_idempotent_ish() {
    let mut e = eng();
    let t = "This is an test. I has a apple. I recieved teh package. 😀 日本語";
    let once = e.fix_all(t);
    let twice = e.fix_all(&once);
    let thrice = e.fix_all(&twice);
    assert!(!twice.is_empty());
    assert!(twice.contains("日本語") && twice.contains("😀"), "{twice}");
    // Should converge quickly; second pass should be (near) stable.
    assert_eq!(twice, thrice, "not converging: {twice:?} vs {thrice:?}");
    // clean text must be stable
    assert_eq!(e.fix_all("This is a test."), "This is a test.");
}

#[test]
fn whitespace_only_and_odd_inputs() {
    let mut e = eng();
    for t in ["", " ", "\n\n\n", "\t", "...", "!!!???", "a", "\u{200B}", "ａｂｃ", "x\u{0}y".split('\u{0}').next().unwrap()] {
        let l = e.lint(t);
        check_ranges(t, &l);
        let _ = e.fix_all(t);
    }
}

// ---- long text ----

#[test]
fn long_text_20k_words() {
    let para = "This is an test of the system. I has a apple and recieved teh package. ";
    // ~15 words per para
    let mut t = String::new();
    while t.split_whitespace().count() < 20_000 {
        t.push_str(para);
        t.push('\n');
    }
    let mut e = eng();
    let st = Instant::now();
    let l = e.lint(&t);
    let d1 = st.elapsed();
    check_ranges(&t, &l);
    assert!(l.len() > 1000);
    let st = Instant::now();
    let out = e.fix_all(&t);
    let d2 = st.elapsed();
    eprintln!("long lint {d1:?} fix_all {d2:?}, lints {}", l.len());
    assert!(d1 < Duration::from_secs(60), "lint too slow {d1:?}");
    assert!(d2 < Duration::from_secs(60), "fix too slow {d2:?}");
    assert!(out.contains("a test") && out.contains("received"));
}

// ---- personal words ----

#[test]
fn personal_words_case_insensitive() {
    let mut e = eng();
    e.set_personal_words(vec!["Zbigniewski".into()]);
    for t in ["My name is Zbigniewski.", "My name is zbigniewski.", "My name is ZBIGNIEWSKI.", "My name is zBiGnIeWsKi."] {
        assert!(!e.lint(t).iter().any(|l| l.kind == "Spelling"), "flagged in {t}");
    }
    // lowercase entry, capitalised use
    e.set_personal_words(vec!["zbigniewski".into()]);
    assert!(!e.lint("My name is Zbigniewski.").iter().any(|l| l.kind == "Spelling"));
    assert!(!e.lint("My name is ZBIGNIEWSKI.").iter().any(|l| l.kind == "Spelling"));
}

#[test]
fn personal_words_replace_and_clear() {
    let mut e = eng();
    let t = "My name is Zbigniewski.";
    e.set_personal_words(vec!["Zbigniewski".into()]);
    assert!(!e.lint(t).iter().any(|l| l.kind == "Spelling"));
    e.set_personal_words(vec![]);
    assert!(e.lint(t).iter().any(|l| l.kind == "Spelling"), "words not cleared");
    e.set_personal_words(vec!["  Zbigniewski  ".into(), "".into(), "   ".into()]);
    assert!(!e.lint(t).iter().any(|l| l.kind == "Spelling"), "trim failed");
}

#[test]
fn personal_words_no_collateral_and_fix_all() {
    let mut e = eng();
    e.set_personal_words(vec!["Zbigniewski".into()]);
    let out = e.fix_all("Zbigniewski recieved teh package.");
    assert!(out.starts_with("Zbigniewski"), "{out}");
    assert!(out.contains("received"), "{out}");
}

#[test]
fn personal_words_unicode_case() {
    let mut e = eng();
    e.set_personal_words(vec!["Ünïcødé".into()]);
    let t = "Hello ÜNÏCØDÉ there.";
    let l = e.lint(t);
    check_ranges(t, &l);
    assert!(!l.iter().any(|l| l.kind == "Spelling"), "{l:?}");
}

#[test]
fn personal_words_ffi_multi_line_crlf() {
    unsafe {
        let h = harper_engine_new(0);
        assert!(harper_set_personal_words(h, c("Zbigniewski\r\nQwertyuiopx\nFoobarbazz").as_ptr()));
        let t = c("Zbigniewski Qwertyuiopx foobarbazz.");
        let j = take(harper_lint(h, t.as_ptr())).unwrap();
        let v: serde_json::Value = serde_json::from_str(&j).unwrap();
        let sp = v.as_array().unwrap().iter().filter(|x| x["kind"] == "Spelling").count();
        assert_eq!(sp, 0, "{j}");
        harper_engine_free(h);
    }
}

// ---- kinds / rules ----

#[test]
fn kind_enabled_unknown_key_false() {
    unsafe {
        let h = harper_engine_new(0);
        for k in ["Nope", "", "spelling", "SPELLING", "Spelling ", "💥"] {
            assert!(!harper_set_kind_enabled(h, c(k).as_ptr(), false), "key {k:?} accepted");
        }
        assert!(harper_set_kind_enabled(h, c("Spelling").as_ptr(), false));
        assert!(harper_set_kind_enabled(h, c("Spelling").as_ptr(), true));
        harper_engine_free(h);
    }
}

#[test]
fn kind_toggle_via_ffi_affects_lint() {
    unsafe {
        let h = harper_engine_new(0);
        let t = c("I recieved teh package.");
        assert!(take(harper_lint(h, t.as_ptr())).unwrap().contains("Spelling"));
        assert!(harper_set_kind_enabled(h, c("Spelling").as_ptr(), false));
        let j = take(harper_lint(h, t.as_ptr())).unwrap();
        assert!(!j.contains("\"Spelling\""), "{j}");
        let f = take(harper_fix_all(h, t.as_ptr())).unwrap();
        assert!(f.contains("recieved"), "disabled kind still fixed: {f}");
        assert!(harper_set_kind_enabled(h, c("Spelling").as_ptr(), true));
        assert!(take(harper_lint(h, t.as_ptr())).unwrap().contains("Spelling"));
        harper_engine_free(h);
    }
}

#[test]
fn rule_enabled_survives_personal_words() {
    let mut e = eng();
    e.set_rule_enabled("SpellCheck", false);
    let t = "I recieved teh package.";
    assert!(!e.lint(t).iter().any(|l| l.kind == "Spelling"));
    e.set_personal_words(vec!["foo".into()]);
    assert!(!e.lint(t).iter().any(|l| l.kind == "Spelling"), "rule config lost after set_personal_words");
}

#[test]
fn rule_enabled_unknown_rule_no_crash() {
    unsafe {
        let h = harper_engine_new(0);
        let _ = harper_set_rule_enabled(h, c("NoSuchRule").as_ptr(), false);
        let t = c("This is an test.");
        assert!(take(harper_fix_all(h, t.as_ptr())).is_some());
        harper_engine_free(h);
    }
}

// ---- null / invalid ----

#[test]
fn null_pointers() {
    unsafe {
        let h = harper_engine_new(0);
        assert!(!h.is_null());
        let t = c("This is an test.");
        assert!(harper_lint(std::ptr::null_mut(), t.as_ptr()).is_null());
        assert!(harper_fix_all(std::ptr::null_mut(), t.as_ptr()).is_null());
        assert!(harper_lint(h, std::ptr::null()).is_null());
        assert!(harper_fix_all(h, std::ptr::null()).is_null());
        assert!(harper_lint(std::ptr::null_mut(), std::ptr::null()).is_null());
        assert!(!harper_set_personal_words(std::ptr::null_mut(), t.as_ptr()));
        assert!(!harper_set_personal_words(h, std::ptr::null()));
        assert!(!harper_set_kind_enabled(std::ptr::null_mut(), c("Spelling").as_ptr(), true));
        assert!(!harper_set_kind_enabled(h, std::ptr::null(), true));
        assert!(!harper_set_rule_enabled(std::ptr::null_mut(), c("SpellCheck").as_ptr(), true));
        assert!(!harper_set_rule_enabled(h, std::ptr::null(), true));
        harper_string_free(std::ptr::null_mut());
        harper_engine_free(std::ptr::null_mut());
        // engine still works
        assert!(take(harper_fix_all(h, t.as_ptr())).is_some());
        harper_engine_free(h);
    }
}

#[test]
fn invalid_utf8_returns_null() {
    unsafe {
        let h = harper_engine_new(0);
        let bad = CString::new(vec![b'a', 0xff, 0xfe, b'b']).unwrap();
        assert!(harper_lint(h, bad.as_ptr()).is_null());
        assert!(harper_fix_all(h, bad.as_ptr()).is_null());
        assert!(!harper_set_personal_words(h, bad.as_ptr()));
        assert!(!harper_set_kind_enabled(h, bad.as_ptr(), true));
        harper_engine_free(h);
    }
}

#[test]
fn version_and_dialects() {
    unsafe {
        let v = CStr::from_ptr(harper_core_version()).to_str().unwrap();
        assert!(!v.is_empty());
        for d in [0u8, 1, 2, 3, 4, 5, 255] {
            let h = harper_engine_new(d);
            assert!(!h.is_null());
            let r = take(harper_fix_all(h, c("This is an test.").as_ptr())).unwrap();
            assert_eq!(r, "This is a test.");
            harper_engine_free(h);
        }
    }
}

#[test]
fn json_shape() {
    unsafe {
        let h = harper_engine_new(0);
        let j = take(harper_lint(h, c("This is an test.").as_ptr())).unwrap();
        let v: serde_json::Value = serde_json::from_str(&j).unwrap();
        let a = v.as_array().unwrap();
        assert!(!a.is_empty());
        for x in a {
            assert!(x["start"].is_u64() && x["end"].is_u64());
            assert!(x["message"].is_string() && x["kind"].is_string());
            assert!(x["suggestion"].is_null() || x["suggestion"].is_string());
        }
        let j = take(harper_lint(h, c("").as_ptr())).unwrap();
        assert_eq!(j, "[]");
        harper_engine_free(h);
    }
}

// ---- concurrency ----

struct SendPtr(*mut HarperEngine);
unsafe impl Send for SendPtr {}
unsafe impl Sync for SendPtr {}

#[test]
fn concurrent_use_single_handle() {
    unsafe {
        let h = SendPtr(harper_engine_new(0));
        let hr = &h;
        std::thread::scope(|s| {
            for i in 0..8 {
                s.spawn(move || {
                    let p = hr.0;
                    for j in 0..15 {
                        let t = c(&format!("😀 This is an test {i}-{j}. I recieved teh package."));
                        let f = take(unsafe { harper_fix_all(p, t.as_ptr()) }).expect("fix null");
                        assert!(f.contains("a test") && f.contains("received"), "{f}");
                        let js = take(unsafe { harper_lint(p, t.as_ptr()) }).expect("lint null");
                        let v: serde_json::Value = serde_json::from_str(&js).unwrap();
                        assert!(!v.as_array().unwrap().is_empty());
                        if (i + j) % 5 == 0 {
                            unsafe {
                                harper_set_kind_enabled(p, c("Style").as_ptr(), j % 2 == 0);
                                harper_set_personal_words(p, c("Foo\nBar").as_ptr());
                            }
                        }
                    }
                });
            }
        });
        harper_engine_free(h.0);
    }
}

#[test]
fn many_engines_create_free() {
    unsafe {
        for _ in 0..20 {
            let h = harper_engine_new(1);
            let r = take(harper_fix_all(h, c("This is an test.").as_ptr())).unwrap();
            assert_eq!(r, "This is a test.");
            harper_engine_free(h);
        }
    }
}
