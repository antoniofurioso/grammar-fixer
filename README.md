# Grammar Fixer

A private, offline, system-wide English grammar fixer for macOS. Press **⌥⌘G** in any app and the text is corrected in place.

- 100% offline: no network calls, no analytics.
- Powered by [Harper](https://github.com/Automattic/harper) (`harper-core`, Apache-2.0).
- Menu bar only, so there's no Dock icon.

> **Status:** early development. Fixing works in native apps (Notes, TextEdit, Mail…) and, through copy & paste, in browsers and Electron apps. Preview window and full preferences are coming (see [Roadmap](#roadmap)).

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
| `harper-ffi/` | Rust static library: C interface around `harper-core` (`lint`, `fix_all`, personal dictionary, rule toggles) |
| `Sources/CHarper` | C header for the Rust library |
| `Sources/HarperKit` | Swift wrapper (`Harper`) |
| `Sources/GrammarFixer` | The menu bar app |
| `Sources/harper-test` | Command-line smoke test |

Releases: pushing a tag `vX.Y.Z` builds the app on GitHub Actions and attaches `GrammarFixer.zip` to a GitHub Release.

## Roadmap

1. ✅ Rust wrapper and Swift test
2. ✅ Menu bar app, hotkey and Accessibility permission flow
3. ✅ Fix in place via the Accessibility API (Notes, TextEdit, Safari)
4. ✅ Clipboard fallback (Chrome, Google Docs), keeping formatting
5. Preview window, undo/restore, "No issues" toast
6. Preferences: launch at login, personal dictionary, rule categories
7. Signed and notarized build

Later: a "Rewrite" hotkey using a local AI model (Ollama).

## License

Apache-2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE). Includes Harper by Automattic (Apache-2.0).
