// C interface of the harper-ffi Rust static library (harper-ffi/src/lib.rs).
// All offsets are UTF-16 code units. Free every returned char* with harper_string_free.
#ifndef HARPER_FFI_H
#define HARPER_FFI_H

#include <stdbool.h>
#include <stdint.h>

typedef struct HarperEngine HarperEngine;

/// dialect: 0 American, 1 British, 2 Canadian, 3 Australian, 4 Indian.
HarperEngine *harper_engine_new(uint8_t dialect);
void harper_engine_free(HarperEngine *e);

/// JSON array: [{"start":u16,"end":u16,"message":str,"suggestion":str|null,"kind":str}]
char *harper_lint(HarperEngine *e, const char *text);
/// Corrected text (first suggestion of every lint applied).
char *harper_fix_all(HarperEngine *e, const char *text);

/// Newline-separated words never flagged.
bool harper_set_personal_words(HarperEngine *e, const char *words);
/// kind: "Spelling", "Grammar", "Style", "Punctuation", ... Returns false if unknown.
bool harper_set_kind_enabled(HarperEngine *e, const char *kind, bool enabled);
bool harper_set_rule_enabled(HarperEngine *e, const char *rule, bool enabled);

/// Built-in LanguageTool English rules (lt-engine). JSON array:
/// [{"start":u16,"end":u16,"message":str,"suggestions":[str],"rule":str,"category":str}]
char *gf_rules_check(const char *text, bool picky);
/// Loads the rule engine (call once in the background at startup).
void gf_rules_warmup(void);

void harper_string_free(char *s);
const char *harper_core_version(void);

#endif
