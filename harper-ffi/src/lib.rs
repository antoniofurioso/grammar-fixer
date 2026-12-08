//! C ABI wrapper around `harper-core`.
//!
//! All offsets returned to callers are **UTF-16 code unit** offsets, so they map
//! directly onto `NSString` / `NSRange` / Accessibility API ranges on macOS.
//! Harper itself works in Unicode scalar (`char`) offsets; we convert here.
//!
//! Strings crossing the boundary are NUL-terminated UTF-8. Every `*mut c_char`
//! returned by this library must be released with `harper_string_free`.

use std::collections::HashSet;
use std::ffi::{CStr, CString, c_char};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::{Arc, Mutex};

use harper_core::linting::{Lint, LintGroup, LintKind, Linter, Suggestion};
use harper_core::parsers::PlainEnglish;
use harper_core::spell::{FstDictionary, MergedDictionary, MutableDictionary};
use harper_core::{Dialect, DictWordMetadata, Document, remove_overlaps};
use serde::Serialize;

// ---------------------------------------------------------------------------
// Pure Rust engine (testable without FFI)
// ---------------------------------------------------------------------------

#[derive(Debug, Serialize, PartialEq)]
pub struct LintOut {
    /// UTF-16 start offset (inclusive).
    pub start: usize,
    /// UTF-16 end offset (exclusive).
    pub end: usize,
    pub message: String,
    /// First suggestion's replacement text for `[start, end)`, or `None`.
    pub suggestion: Option<String>,
    /// Harper category, e.g. "Spelling", "Grammar".
    pub kind: String,
}

pub struct Engine {
    dialect: Dialect,
    personal_words: Vec<String>,
    personal_lower: HashSet<String>,
    disabled_kinds: HashSet<String>,
    dict: Arc<MergedDictionary>,
    linter: LintGroup,
}

fn build(dialect: Dialect, words: &[String]) -> (Arc<MergedDictionary>, LintGroup) {
    let mut merged = MergedDictionary::new();
    merged.add_dictionary(FstDictionary::curated());
    if !words.is_empty() {
        let mut personal = MutableDictionary::new();
        for w in words {
            personal.append_word_str(w, DictWordMetadata::default());
        }
        merged.add_dictionary(Arc::new(personal));
    }
    let dict = Arc::new(merged);
    let linter = LintGroup::new_curated(dict.clone(), dialect);
    (dict, linter)
}

impl Engine {
    pub fn new(dialect: Dialect) -> Self {
        let (dict, linter) = build(dialect, &[]);
        Self {
            dialect,
            personal_words: Vec::new(),
            personal_lower: HashSet::new(),
            disabled_kinds: HashSet::new(),
            dict,
            linter,
        }
    }

    /// Replace the personal dictionary. Words are never flagged as misspelled.
    pub fn set_personal_words(&mut self, words: Vec<String>) {
        let words: Vec<String> = words
            .into_iter()
            .map(|w| w.trim().to_string())
            .filter(|w| !w.is_empty())
            .collect();
        // Build everything first, then assign, so a panic can't leave state half-updated.
        let lower = words.iter().map(|w| w.to_lowercase()).collect();
        let (dict, linter) = build(self.dialect, &words);
        // Keep any per-rule config the caller may have set.
        let linter = linter.with_lint_config(self.linter.config.clone());
        self.personal_lower = lower;
        self.personal_words = words;
        self.dict = dict;
        self.linter = linter;
    }

    /// Enable/disable a whole Harper category (LintKind string key, e.g. "Spelling").
    pub fn set_kind_enabled(&mut self, kind: &str, enabled: bool) {
        if enabled {
            self.disabled_kinds.remove(kind);
        } else {
            self.disabled_kinds.insert(kind.to_string());
        }
    }

    /// Enable/disable a single Harper rule by name (e.g. "SpellCheck").
    /// Returns false if no such rule exists.
    pub fn set_rule_enabled(&mut self, rule: &str, enabled: bool) -> bool {
        if !self.linter.contains_key(rule) {
            return false;
        }
        self.linter.config.set_rule_enabled(rule, enabled);
        true
    }

    fn raw_lints(&mut self, chars: &[char]) -> Vec<Lint> {
        let doc = Document::new_from_chars(chars.into(), &PlainEnglish, self.dict.as_ref());
        let mut lints = self.linter.lint(&doc);
        lints.retain(|l| {
            if self.disabled_kinds.contains(&l.lint_kind.to_string_key()) {
                return false;
            }
            if l.span.end > chars.len() || l.span.start > l.span.end {
                return false;
            }
            // Personal words only suppress spelling/typo lints (so "an" in the list can't hide a/an).
            let spelling = matches!(l.lint_kind, LintKind::Spelling | LintKind::Typo);
            if !spelling || self.personal_lower.is_empty() {
                return true;
            }
            let flagged: String = chars[l.span.start..l.span.end].iter().collect();
            !self.personal_lower.contains(&flagged.to_lowercase())
        });
        remove_overlaps(&mut lints);
        lints
    }

    pub fn lint(&mut self, text: &str) -> Vec<LintOut> {
        let chars: Vec<char> = text.chars().collect();
        let utf16 = utf16_prefix(&chars);
        let mut lints = self.raw_lints(&chars);
        lints.sort_by_key(|l| l.span.start);
        lints
            .into_iter()
            .map(|l| LintOut {
                start: utf16[l.span.start],
                end: utf16[l.span.end],
                message: l.message.clone(),
                suggestion: l
                    .suggestions
                    .first()
                    .map(|s| replacement_text(s, &chars[l.span.start..l.span.end])),
                kind: l.lint_kind.to_string_key(),
            })
            .collect()
    }

    pub fn fix_all(&mut self, text: &str) -> String {
        let mut chars: Vec<char> = text.chars().collect();
        let mut lints = self.raw_lints(&chars);
        // Apply back-to-front so earlier spans stay valid.
        lints.sort_by_key(|l| std::cmp::Reverse(l.span.start));
        for l in lints {
            if let Some(s) = l.suggestions.first() {
                s.apply(l.span, &mut chars);
            }
        }
        chars.into_iter().collect()
    }
}

/// What the span `[start,end)` becomes after applying `s`.
fn replacement_text(s: &Suggestion, original: &[char]) -> String {
    match s {
        Suggestion::ReplaceWith(c) => c.iter().collect(),
        Suggestion::Remove => String::new(),
        Suggestion::InsertAfter(c) => original.iter().chain(c.iter()).collect(),
    }
}

/// `out[i]` = UTF-16 offset of char index `i`; `out.len() == chars.len() + 1`.
fn utf16_prefix(chars: &[char]) -> Vec<usize> {
    let mut out = Vec::with_capacity(chars.len() + 1);
    let mut acc = 0;
    out.push(0);
    for c in chars {
        acc += c.len_utf16();
        out.push(acc);
    }
    out
}

fn parse_kind_key(s: &str) -> Option<LintKind> {
    LintKind::from_string_key(s)
}

// ---------------------------------------------------------------------------
// C ABI
// ---------------------------------------------------------------------------

/// Opaque handle. Internally synchronised, safe to call from any thread.
pub struct HarperEngine(Mutex<Engine>);

unsafe fn cstr<'a>(p: *const c_char) -> Option<&'a str> {
    if p.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(p) }.to_str().ok()
}

fn to_c(s: String) -> *mut c_char {
    // Interior NULs are impossible in valid output except if input had them; strip them.
    let s = if s.contains('\0') { s.replace('\0', "") } else { s };
    CString::new(s).map(|c| c.into_raw()).unwrap_or(std::ptr::null_mut())
}

fn guard<T>(default: T, f: impl FnOnce() -> T) -> T {
    catch_unwind(AssertUnwindSafe(f)).unwrap_or(default)
}

fn with_engine<T>(e: *mut HarperEngine, default: T, f: impl FnOnce(&mut Engine) -> T) -> T {
    if e.is_null() {
        return default;
    }
    guard(default, || {
        let h = unsafe { &*e };
        let mut g = h.0.lock().unwrap_or_else(|p| p.into_inner());
        f(&mut g)
    })
}

/// dialect: 0 American, 1 British, 2 Canadian, 3 Australian, 4 Indian.
#[unsafe(no_mangle)]
pub extern "C" fn harper_engine_new(dialect: u8) -> *mut HarperEngine {
    guard(std::ptr::null_mut(), || {
        let d = match dialect {
            1 => Dialect::British,
            2 => Dialect::Canadian,
            3 => Dialect::Australian,
            4 => Dialect::Indian,
            _ => Dialect::American,
        };
        Box::into_raw(Box::new(HarperEngine(Mutex::new(Engine::new(d)))))
    })
}

/// # Safety
/// `e` must come from `harper_engine_new` and not be used afterwards.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn harper_engine_free(e: *mut HarperEngine) {
    if !e.is_null() {
        drop(unsafe { Box::from_raw(e) });
    }
}

/// Lint `text`. Returns a JSON array of
/// `{start, end, message, suggestion|null, kind}` (UTF-16 offsets), or NULL on error.
///
/// # Safety
/// `text` must be a valid NUL-terminated UTF-8 string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn harper_lint(e: *mut HarperEngine, text: *const c_char) -> *mut c_char {
    let Some(text) = (unsafe { cstr(text) }) else {
        return std::ptr::null_mut();
    };
    with_engine(e, std::ptr::null_mut(), |eng| {
        serde_json::to_string(&eng.lint(text))
            .map(to_c)
            .unwrap_or(std::ptr::null_mut())
    })
}

/// Apply the first suggestion of every lint. Returns corrected text, or NULL on error.
///
/// # Safety
/// `text` must be a valid NUL-terminated UTF-8 string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn harper_fix_all(e: *mut HarperEngine, text: *const c_char) -> *mut c_char {
    let Some(text) = (unsafe { cstr(text) }) else {
        return std::ptr::null_mut();
    };
    with_engine(e, std::ptr::null_mut(), |eng| to_c(eng.fix_all(text)))
}

/// Replace the personal dictionary. `words` = newline-separated list.
///
/// # Safety
/// `words` must be a valid NUL-terminated UTF-8 string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn harper_set_personal_words(e: *mut HarperEngine, words: *const c_char) -> bool {
    let Some(words) = (unsafe { cstr(words) }) else {
        return false;
    };
    with_engine(e, false, |eng| {
        eng.set_personal_words(words.lines().map(String::from).collect());
        true
    })
}

/// Enable/disable a Harper category by key ("Spelling", "Grammar", "Style", ...).
/// Returns false if the key is unknown.
///
/// # Safety
/// `kind` must be a valid NUL-terminated UTF-8 string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn harper_set_kind_enabled(
    e: *mut HarperEngine,
    kind: *const c_char,
    enabled: bool,
) -> bool {
    let Some(kind) = (unsafe { cstr(kind) }) else {
        return false;
    };
    let Some(k) = parse_kind_key(kind) else {
        return false;
    };
    with_engine(e, false, |eng| {
        eng.set_kind_enabled(&k.to_string_key(), enabled);
        true
    })
}

/// Enable/disable a single Harper rule by name.
///
/// # Safety
/// `rule` must be a valid NUL-terminated UTF-8 string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn harper_set_rule_enabled(
    e: *mut HarperEngine,
    rule: *const c_char,
    enabled: bool,
) -> bool {
    let Some(rule) = (unsafe { cstr(rule) }) else {
        return false;
    };
    with_engine(e, false, |eng| eng.set_rule_enabled(rule, enabled))
}

/// Free a string returned by this library.
///
/// # Safety
/// `s` must come from this library and not be used afterwards.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn harper_string_free(s: *mut c_char) {
    if !s.is_null() {
        drop(unsafe { CString::from_raw(s) });
    }
}

// ---------------------------------------------------------------------------
// LanguageTool English rules (lt-engine, LGPL-2.1), shared and loaded once
// ---------------------------------------------------------------------------

static RULES: std::sync::OnceLock<lt_engine::Engine> = std::sync::OnceLock::new();

fn rules() -> &'static lt_engine::Engine { RULES.get_or_init(|| lt_engine::Engine::new(false)) }

#[derive(Serialize)]
struct RuleOut {
    start: usize,
    end: usize,
    message: String,
    suggestions: Vec<String>,
    rule: String,
    category: String,
}

/// Loads the rule engine now (call once in the background at startup; ~0.3 s).
#[unsafe(no_mangle)]
pub extern "C" fn gf_rules_warmup() {
    guard((), || { rules(); });
}

/// Checks `text` with the built-in LanguageTool English rules. Returns a JSON array of
/// `{start, end, message, suggestions, rule, category}` with UTF-16 offsets, or NULL on error.
///
/// # Safety
/// `text` must be a valid NUL-terminated UTF-8 string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gf_rules_check(text: *const c_char, picky: bool) -> *mut c_char {
    let Some(text) = (unsafe { cstr(text) }) else { return std::ptr::null_mut() };
    guard(std::ptr::null_mut(), || {
        // byte offset → UTF-16 offset
        let mut map = vec![0usize; text.len() + 1];
        let mut u = 0;
        for (b, c) in text.char_indices() {
            for k in b..b + c.len_utf8() { map[k] = u; }
            u += c.len_utf16();
        }
        map[text.len()] = u;
        let out: Vec<RuleOut> = rules().check_opts(text, picky).into_iter().map(|m| RuleOut {
            start: map[m.start], end: map[m.end], message: m.message, suggestions: m.suggestions,
            rule: m.rule_id, category: m.category,
        }).collect();
        serde_json::to_string(&out).map(to_c).unwrap_or(std::ptr::null_mut())
    })
}

/// harper-core version string (static, do not free).
#[unsafe(no_mangle)]
pub extern "C" fn harper_core_version() -> *const c_char {
    static V: std::sync::OnceLock<CString> = std::sync::OnceLock::new();
    V.get_or_init(|| CString::new(harper_core::core_version()).unwrap())
        .as_ptr()
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    fn eng() -> Engine {
        Engine::new(Dialect::American)
    }

    #[test]
    fn fixes_article() {
        assert_eq!(eng().fix_all("This is an test."), "This is a test.");
    }

    #[test]
    fn clean_text_unchanged() {
        let t = "This is a test.";
        let mut e = eng();
        assert!(e.lint(t).is_empty());
        assert_eq!(e.fix_all(t), t);
    }

    #[test]
    fn empty_text() {
        let mut e = eng();
        assert!(e.lint("").is_empty());
        assert_eq!(e.fix_all(""), "");
    }

    #[test]
    fn utf16_offsets_after_emoji() {
        // 😀 is 1 char but 2 UTF-16 units.
        let t = "😀 This is an test.";
        let lints = eng().lint(t);
        let l = lints.iter().find(|l| l.suggestion.as_deref() == Some("a")).unwrap();
        let u: Vec<u16> = t.encode_utf16().collect();
        assert_eq!(String::from_utf16(&u[l.start..l.end]).unwrap(), "an");
    }

    #[test]
    fn personal_words_suppress_spelling() {
        let mut e = eng();
        let t = "My name is Zbigniewski.";
        assert!(e.lint(t).iter().any(|l| l.kind == "Spelling"));
        e.set_personal_words(vec!["Zbigniewski".into()]);
        assert!(!e.lint(t).iter().any(|l| l.kind == "Spelling"));
    }

    #[test]
    fn disable_kind() {
        let mut e = eng();
        let t = "I recieved teh package.";
        assert!(e.lint(t).iter().any(|l| l.kind == "Spelling"));
        e.set_kind_enabled("Spelling", false);
        assert!(!e.lint(t).iter().any(|l| l.kind == "Spelling"));
    }

    #[test]
    fn multiple_fixes_back_to_front() {
        let out = eng().fix_all("This is an test. I has a apple.");
        assert!(out.contains("a test"), "{out}");
        assert!(out.contains("an apple"), "{out}");
    }

    #[test]
    fn ffi_roundtrip() {
        unsafe {
            let e = harper_engine_new(0);
            let t = CString::new("This is an test.").unwrap();
            let r = harper_fix_all(e, t.as_ptr());
            assert_eq!(CStr::from_ptr(r).to_str().unwrap(), "This is a test.");
            harper_string_free(r);
            let j = harper_lint(e, t.as_ptr());
            let v: serde_json::Value = serde_json::from_str(CStr::from_ptr(j).to_str().unwrap()).unwrap();
            assert!(v.as_array().unwrap().len() >= 1);
            harper_string_free(j);
            assert!(harper_lint(e, std::ptr::null()).is_null());
            assert!(!harper_set_kind_enabled(e, CString::new("Nope").unwrap().as_ptr(), false));
            harper_engine_free(e);
        }
    }
}
