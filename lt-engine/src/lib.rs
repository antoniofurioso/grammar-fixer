//! lt-engine: LanguageTool's English rules, running natively in Rust (no Java, no server).
//! LGPL-2.1-or-later; see LICENSE-NOTE.md.

pub mod analysis;
pub mod dict;
pub mod engine;
pub mod matcher;
pub mod onlp;
pub mod rules;
pub mod text;

pub use engine::{Engine, RuleMatch, Stats};
