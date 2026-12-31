# Grammar Fixer

A private, offline, system-wide English grammar fixer for macOS. Press **⌥⌘G** in any app and the text is corrected in place.

- Your text never leaves your Mac, and there are no analytics. The only internet request is a daily check for a new version on GitHub (Preferences → General → Updates turns it off).
- Powered by [Harper](https://github.com/Automattic/harper) (`harper-core`, Apache-2.0).
- Menu bar only, so there's no Dock icon.

> **Status:** usable. Fix-all hotkey with preview, live underlines, personal dictionary, rule toggles, a local-AI rewrite hotkey (Ollama) and a dictation hook (FluidVoice). Not notarized (see Install).

## Install

Requires a Mac with Apple Silicon (M1 or later) running macOS 13 or newer.

**One line (Terminal):**

```bash
curl -fsSL https://raw.githubusercontent.com/antoniofurioso/grammar-fixer/main/scripts/install.sh | bash
```

**Or manually:**

1. Download `GrammarFixer.zip` from the [latest release](https://github.com/antoniofurioso/grammar-fixer/releases/latest).
2. Double-click the zip, then drag **GrammarFixer.app** into **Applications**.
3. The app isn't notarized yet, so the first time you open it, **right-click → Open → Open**. If macOS says it's damaged, run:
   ```bash
   xattr -dr com.apple.quarantine /Applications/GrammarFixer.app
   ```
4. Follow the welcome window to allow **Accessibility** access (System Settings → Privacy & Security → Accessibility → turn **GrammarFixer** on).

> After updating to a new version, macOS may forget the permission. If the hotkey stops working, open the Accessibility list, remove GrammarFixer with **–**, and turn it on again.

## Use

| | |
|---|---|
| **⌥⌘G** | Fix grammar in the selection (or the whole field). Shows a preview: **↩** apply, **⎋** cancel |
| **⌃⌥⌘R** | AI rewrite with a local model via [Ollama](https://ollama.com) (always previewed) |
| Underlines | Red = spelling, orange = grammar, blue = style. Click an underlined word to see the fix, apply it or add the word to your dictionary |
| Menu | Fix now · AI rewrite · Restore last · Underline while typing · Pause · Preferences |

Checking uses three engines, all on this Mac: **Harper** (built in, instant), **LanguageTool's ~5,700 English rules** running in our own Rust engine `lt-engine` (built in — no Java, no server; ~85 MB RAM, a few ms per sentence) and optional **AI proofreading** with your Ollama model (catches real-word mistakes such as "god" → "good"). Purple underlines are AI findings.

How a full fix works: the AI model proposes small fixes first (1–2 words at a time; anything that rewords is discarded), then the rules fix what is left, one fix per sentence until clean. On our 118-sentence benchmark (`python3 Tests/Benchmark/bench.py app`): Harper alone 43%, LanguageTool 64%, llama3.2 alone 85%, **combined 88%**, with 19/20 correct sentences left untouched.

Preferences: shortcuts, preview on/off, underlines on/off, open at login, personal dictionary, rule categories, Ollama model & rewrite style, dictation endpoint.

**Dictation (FluidVoice or any app with an "OpenAI-compatible" provider):** turn on Preferences → Dictation, then add a provider with base URL `http://127.0.0.1:11500/v1`, any API key, model `grammar-fixer` (or `grammar-fixer-rewrite` for grammar + AI rewrite). Transcripts come back corrected. The endpoint listens on this Mac only and refuses web pages.

**Browser extension (Chrome, Edge, Brave, Arc, Firefox):** underlines and one-click fixes inside web pages (Teams, Gmail, Slack web…), changing only the word: links, lists and paragraphs stay intact. It checks through the app on this Mac (same local port; only the extension may use it, web pages are refused). Install from Preferences → Browsers: click your browser, then follow the steps shown (browsers don't let apps add extensions silently, so the last step is yours). When the app updates, the extension updates itself too. In Firefox it's removed when Firefox quits, unless the release includes the Mozilla-signed extension. Once the app has seen the extension in a browser family (Firefox, or Chrome/Edge/Brave/Arc together), it no longer reads those browsers through Accessibility while you type, also after a restart. **⌥⌘G** still reads the text box you press it in. If you remove the extension, turn off Preferences → Browsers to get the app's own underlines back. Source: [`extension/`](extension/).

**Automation:** `open grammarfixer://fix`, `grammarfixer://rewrite`, `grammarfixer://restore` (always previewed).

**AI rewrite setup:** `brew install ollama && brew services start ollama && ollama pull llama3.2`, then pick the model in Preferences → AI Rewrite.

Details:

- Select text and press **⌥⌘G** to fix the selection, or press it with nothing selected to fix the whole field.
- Native Mac apps are edited in place, so formatting and **⌘Z** undo are kept.
- Where that isn't possible (Chrome, Google Docs, Slack…), it copies the text, fixes it and pastes it back. Formatting is kept, ⌘Z undoes it, and your clipboard is restored afterwards.
- Password fields are never touched.
- Menu bar icon: **Fix now**, **Pause**, **Preferences…** (change the hotkey), **Quit**.

## Build from source

You need the [Rust toolchain](https://rustup.rs) and the Xcode Command Line Tools (`xcode-select --install`).

```bash
./scripts/create-signing-cert.sh   # once: local signing identity, so macOS keeps the Accessibility permission across rebuilds
./scripts/test.sh             # Rust tests + Swift smoke test + HTML patch tests
./scripts/build-app.sh 0.1.0  # → dist/GrammarFixer.app and dist/GrammarFixer.zip
```

Layout:

| Path | What |
|---|---|
| `harper-ffi/` | Rust static library: C interface around `harper-core` and `lt-engine` |
| `lt-engine/` | Rust engine running LanguageTool's English rules (LGPL-2.1): tokenizer, tagger, disambiguation, OpenNLP chunker port, pattern matcher. `tools/convert.py` regenerates `data/` from a LanguageTool install; `cargo run --release --example conformance` scores it on LanguageTool's 23k example sentences |
| `Sources/CHarper` | C header for the Rust library |
| `Sources/HarperKit` | Swift wrapper (`Harper`) |
| `Sources/GrammarFixer` | The menu bar app |
| `Sources/harper-test` | Command-line smoke test |

Releases: pushing a tag `vX.Y.Z` builds the app on GitHub Actions and attaches `GrammarFixer.zip` to a GitHub Release. Installed apps pick it up within a day. Two optional sets of repository secrets (Settings → Secrets and variables → Actions):

| Secrets | What they do |
|---|---|
| `SIGNING_P12`, `SIGNING_P12_PASSWORD` | Same signature on every release, so updates install silently and macOS keeps the Accessibility permission. Create them once with `scripts/create-release-secrets.sh`. Keep them safe: whoever has them can sign updates. |
| `AMO_JWT_ISSUER`, `AMO_JWT_SECRET` | Mozilla signs the extension: permanent one-click install in Firefox. From [addons.mozilla.org → API keys](https://addons.mozilla.org/developers/addon/api/key/). |

## Roadmap

1. ✅ Rust wrapper and Swift test
2. ✅ Menu bar app, hotkey and Accessibility permission flow
3. ✅ Fix in place via the Accessibility API (Notes, TextEdit, Safari)
4. ✅ Clipboard fallback (Chrome, Google Docs), keeping formatting
5. ✅ Preview window, undo/restore, "No issues" toast
6. ✅ Preferences: launch at login, personal dictionary, rule categories
7. ⏸ Signed and notarized build (skipped for now)
8. ✅ Live underlines while typing
9. ✅ AI "Rewrite" hotkey (Ollama) and dictation endpoint (FluidVoice)

## License

Apache-2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE). Includes Harper by Automattic (Apache-2.0). The `lt-engine` library and its data are LGPL-2.1-or-later (derived from LanguageTool's English rules and dictionaries); OpenNLP models are Apache-2.0. See `lt-engine/LICENSE-NOTE.md`.
