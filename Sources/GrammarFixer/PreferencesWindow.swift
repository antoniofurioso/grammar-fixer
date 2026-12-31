import AppKit
import ServiceManagement
import SwiftUI

/// Preferences: General, Dictionary, Rules, AI Rewrite, Dictation, Browsers.
@MainActor
final class PreferencesWindow {
    private var window: NSWindow?
    var dictationStatus: () -> String = { "Off" }

    func show() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 460),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
            w.title = "Grammar Fixer Preferences"
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: PreferencesView(dictationStatus: { [weak self] in self?.dictationStatus() ?? "" }))
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

private struct PreferencesView: View {
    let dictationStatus: () -> String

    var body: some View {
        TabView {
            GeneralTab().tabItem { Label("General", systemImage: "gearshape") }
            DictionaryTab().tabItem { Label("Dictionary", systemImage: "book") }
            RulesTab().tabItem { Label("Rules", systemImage: "checklist") }
            RewriteTab().tabItem { Label("AI Rewrite", systemImage: "sparkles") }
            DictationTab(status: dictationStatus).tabItem { Label("Dictation", systemImage: "mic") }
            BrowserTab().tabItem { Label("Browsers", systemImage: "globe") }
        }
        .padding(16)
        .frame(width: 700, height: 560)
    }
}

// MARK: General

private struct GeneralTab: View {
    @State private var preview = Settings.showPreview
    @State private var live = Settings.liveUnderline
    @State private var login = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?

    var body: some View {
        Form {
            Section("Shortcuts") {
                LabeledContent("Fix grammar:") { ShortcutRecorder(which: .fix) }
                LabeledContent("AI rewrite:") { ShortcutRecorder(which: .rewrite) }
                Text("Click a box, then press the new keys (must include ⌘ or ⌃). Esc cancels.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("Behaviour") {
                Toggle("Show a preview before fixing", isOn: $preview)
                    .onChange(of: preview) { Settings.showPreview = $0; Settings.notifyChanged() }
                Text("When off, fixes are applied right away (⌘Z or “Restore last” undo them). AI rewrites always show a preview.")
                    .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Toggle("Underline mistakes while typing", isOn: $live)
                    .onChange(of: live) { Settings.liveUnderline = $0; Settings.notifyChanged() }
                Text("Works in Mac apps and Safari. Click an underlined word to see the fix.")
                    .font(.footnote).foregroundStyle(.secondary)
                Toggle("Open at login", isOn: $login)
                    .onChange(of: login) { on in
                        do {
                            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                            loginError = nil
                        } catch {
                            loginError = "Couldn't change it: \(error.localizedDescription). Is the app in Applications?"
                        }
                        let actual = SMAppService.mainApp.status == .enabled
                        if actual != login { login = actual }
                    }
                if let loginError { Text(loginError).font(.footnote).foregroundStyle(.red) }
            }
            UpdateSection()
        }
        .formStyle(.grouped)
    }
}

private struct UpdateSection: View {
    @ObservedObject private var updater = Updater.shared
    @State private var auto = Settings.autoUpdate

    var body: some View {
        Section("Updates") {
            Toggle("Update automatically", isOn: $auto)
                .onChange(of: auto) { Settings.autoUpdate = $0; Settings.notifyChanged() }
            HStack {
                Text(status).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                if let r = updater.ready {
                    Button("Install \(r.version)") { updater.install() }
                } else {
                    Button("Check now") { updater.check() }
                }
            }
            Text("Asks GitHub for the latest version once a day. Your text is never sent.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var status: String {
        switch updater.state {
        case .idle: "Version \(Updater.currentVersion)"
        case .checking: "Checking…"
        case .downloading(let v): "Downloading \(v)…"
        case .upToDate: "Version \(Updater.currentVersion) is the latest."
        case .ready(let r): r.sameSigner ? "\(r.version) installs by itself when you're not using the Mac."
            : "\(r.version) is ready. After installing, macOS asks for Accessibility access again."
        case .installing: "Installing…"
        case .failed(let m): m
        }
    }
}

/// Click-to-record shortcut field.
struct ShortcutRecorder: View {
    enum Which { case fix, rewrite }
    let which: Which
    @State private var shortcut: Shortcut
    @State private var recording = false
    @State private var monitor: Any?

    init(which: Which) {
        self.which = which
        _shortcut = State(initialValue: which == .fix ? Settings.fixShortcut : Settings.rewriteShortcut)
    }

    private var defaultValue: Shortcut { which == .fix ? .defaultFix : .defaultRewrite }
    private var id: UInt32 { which == .fix ? HotkeyID.fix : HotkeyID.rewrite }

    var body: some View {
        HStack {
            Button(action: { recording ? stop() : start() }) {
                Text(recording ? "Press shortcut…" : shortcut.displayString).frame(minWidth: 120)
            }
            if shortcut != defaultValue && !recording {
                Button("Reset") { store(defaultValue); Settings.notifyChanged() }
            }
        }
        .onDisappear(perform: stop)
        // Closing the window or switching apps ends recording, so keys are never left swallowed.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in stop() }
    }

    private func store(_ s: Shortcut) {
        shortcut = s
        if which == .fix { Settings.fixShortcut = s } else { Settings.rewriteShortcut = s }
    }

    private func start() {
        recording = true
        // Release the current hotkeys so pressing them records instead of firing.
        HotkeyCenter.shared.isRecording = true
        HotkeyCenter.shared.unregister(id: HotkeyID.fix)
        HotkeyCenter.shared.unregister(id: HotkeyID.rewrite)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            if e.keyCode == 53 { stop(); return nil } // Esc
            if let s = Shortcut(event: e) { save(s); return nil }
            NSSound.beep()
            return nil
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if recording {
            recording = false
            HotkeyCenter.shared.isRecording = false
            Settings.notifyChanged() // AppDelegate re-registers the shortcuts.
        }
    }

    private func save(_ s: Shortcut) {
        let other = which == .fix ? Settings.rewriteShortcut : Settings.fixShortcut
        guard s != other else {
            NSSound.beep()
            Toast.show("Already used for the other action", symbol: "exclamationmark.triangle.fill", duration: 2.5)
            return
        }
        // Only keep it if macOS accepts it (not already taken by another app).
        guard HotkeyCenter.shared.isAvailable(s) else {
            NSSound.beep()
            Toast.show("\(s.displayString) is used by another app", symbol: "exclamationmark.triangle.fill", duration: 2.5)
            return
        }
        store(s)
        stop()
    }
}

// MARK: Dictionary

private struct DictionaryTab: View {
    @State private var words = Settings.personalWords
    @State private var newWord = ""
    @State private var selection = Set<String>()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Words that are never flagged: your name, brands, Italian or Polish words…")
                .foregroundStyle(.secondary)
            HStack {
                TextField("Add a word", text: $newWord).onSubmit(add)
                Button("Add", action: add).disabled(newWord.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            List(words, id: \.self, selection: $selection) { Text($0) }
                .frame(minHeight: 220)
            HStack {
                Button("Remove selected") {
                    words.removeAll { selection.contains($0) }
                    selection = []
                    save()
                }
                .disabled(selection.isEmpty)
                Spacer()
                Text("\(words.count) words").foregroundStyle(.secondary)
            }
        }
        .padding(8)
    }

    private func add() {
        // Accept several at once: "Furioso, Eyedex, perché"
        let new = newWord.split(whereSeparator: { $0 == "," || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        for w in new where !words.contains(where: { $0.caseInsensitiveCompare(w) == .orderedSame }) { words.append(w) }
        words.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        newWord = ""
        save()
    }

    private func save() {
        Settings.personalWords = words
        Settings.notifyChanged()
    }
}

// MARK: Rules

private struct RulesTab: View {
    @State private var disabled = Settings.disabledKinds
    @State private var useLT = Settings.useLanguageTool
    @State private var picky = Settings.pickyMode
    @State private var ai = Settings.aiProofread
    @State private var aiLive = Settings.aiProofreadLive

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            GroupBox("Checkers (all run on this Mac)") {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Harper — built in, instant.").font(.callout)
                    Toggle("LanguageTool rules — ~5,700 grammar and style rules, built in", isOn: $useLT)
                        .onChange(of: useLT) { Settings.useLanguageTool = $0; Settings.notifyChanged() }
                    Toggle("Picky mode (more style and typography suggestions)", isOn: $picky)
                        .onChange(of: picky) { Settings.pickyMode = $0; Settings.notifyChanged() }.disabled(!useLT)
                    Toggle("AI proofreading — catches real-word mistakes like “god” → “good”", isOn: $ai)
                        .onChange(of: ai) { Settings.aiProofread = $0; Settings.notifyChanged() }
                    Toggle("Also while typing (uses more battery)", isOn: $aiLive)
                        .onChange(of: aiLive) { Settings.aiProofreadLive = $0; Settings.notifyChanged() }.disabled(!ai)
                        .padding(.leading, 18)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Text("Turn off kinds of suggestions you don't want.").foregroundStyle(.secondary)
            List(RuleCategory.all, id: \.key) { c in
                Toggle(isOn: Binding(
                    get: { !disabled.contains(c.key) },
                    set: { on in
                        if on { disabled.remove(c.key) } else { disabled.insert(c.key) }
                        Settings.disabledKinds = disabled
                        Settings.notifyChanged()
                    })) {
                    VStack(alignment: .leading) {
                        Text(c.name)
                        Text(c.example).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            HStack {
                Button("Turn all on") { disabled = []; Settings.disabledKinds = []; Settings.notifyChanged() }
                Spacer()
            }
        }
        .padding(8)
    }
}

// MARK: AI Rewrite

private struct RewriteTab: View {
    @State private var url = Settings.ollamaURL
    @State private var model = Settings.ollamaModel
    @State private var instruction = Settings.rewriteInstruction
    @State private var models: [String]?
    @State private var checking = false

    var body: some View {
        Form {
            Section {
                Text("“AI rewrite” (\(Settings.rewriteShortcut.displayString)) rewrites the selected text with a local AI model run by **Ollama**. Nothing leaves your Mac. You always see a preview first.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section("Ollama") {
                HStack {
                    TextField("Address", text: $url).onSubmit { save(); refresh() }
                    Button(checking ? "Checking…" : "Check") { save(); refresh() }.disabled(checking)
                }
                if let models, !models.isEmpty {
                    Picker("Model", selection: $model) {
                        ForEach(models, id: \.self) { Text($0).tag($0) }
                    }
                    .onChange(of: model) { _ in save() }
                    Text("llama3.2 = best quality (≈2 GB RAM while in use). qwen2.5:1.5b = lighter and faster (≈1 GB), slightly less accurate. Used both for proofreading and AI rewrite; it unloads itself when idle.")
                        .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else if models != nil {
                    Text("Ollama is running but has no models. In Terminal run: ollama pull llama3.2")
                        .font(.footnote).foregroundStyle(.orange)
                } else {
                    Text("Ollama isn't running. Install it from ollama.com, open it, then click Check.")
                        .font(.footnote).foregroundStyle(.orange)
                }
            }
            Section("Style") {
                Picker("Preset", selection: Binding(get: { RewriteStyle.allCases.first { $0.instruction == instruction } },
                                                    set: { if let s = $0 { instruction = s.instruction; save() } })) {
                    ForEach(RewriteStyle.allCases) { Text($0.name).tag(Optional($0)) }
                    Text("Custom").tag(RewriteStyle?.none)
                }
                TextEditor(text: $instruction).font(.body).frame(height: 70)
                    .onChange(of: instruction) { _ in save() }
            }
        }
        .formStyle(.grouped)
        .task { refresh() }
    }

    private func save() {
        Settings.ollamaURL = url
        Settings.ollamaModel = model
        Settings.rewriteInstruction = instruction
    }

    private func refresh() {
        checking = true
        Task {
            let m = await OllamaRewriter.models(baseURL: url)
            models = m
            if let m, !m.isEmpty, !m.contains(model) { model = m[0]; save() }
            checking = false
        }
    }
}

// MARK: Dictation

private struct DictationTab: View {
    let status: () -> String
    @State private var on = Settings.dictationServer
    @State private var port = String(Settings.dictationPort)
    @State private var statusText = ""

    var body: some View {
        Form {
            Section {
                Toggle("Correct dictated text (local endpoint for dictation apps)", isOn: $on)
                    .onChange(of: on) { Settings.dictationServer = $0; Settings.notifyChanged(); refreshSoon() }
                HStack {
                    Text("Port")
                    TextField("11500", text: $port).frame(width: 80)
                        .onSubmit {
                            if let p = UInt16(port), p > 1024 { Settings.dictationPort = p; Settings.notifyChanged(); refreshSoon() }
                        }
                    Spacer()
                    Text(statusText).font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section("FluidVoice setup") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("1. Open **FluidVoice → Settings → AI** (AI Enhancement / Providers).")
                    Text("2. Add a provider of type **OpenAI-compatible**.")
                    Text("3. Base URL: **http://127.0.0.1:\(port)/v1** — API key: anything (e.g. `local`).")
                    Text("4. Model: **grammar-fixer** (grammar only) or **grammar-fixer-rewrite** (grammar + Ollama rewrite).")
                    Text("5. Select that provider for dictation. Each transcript now arrives corrected.")
                }
                .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Copy base URL") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString("http://127.0.0.1:\(port)/v1", forType: .string)
                    }
                    if NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.FluidApp.app") != nil {
                        Button("Open FluidVoice") {
                            if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.FluidApp.app") {
                                NSWorkspace.shared.openApplication(at: u, configuration: .init())
                            }
                        }
                    }
                }
            }
            Section("Other dictation apps & Shortcuts") {
                Text("Any app that supports an OpenAI-compatible provider works the same way. Automations can also open **grammarfixer://fix** or **grammarfixer://rewrite** to fix the text field in front.")
                    .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .onAppear { statusText = status() }
    }

    private func refreshSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { statusText = status() }
    }
}

// MARK: Browsers

private struct BrowserTab: View {
    @State private var on = Settings.browserExtension
    @State private var statusText = BrowserExtension.status
    @State private var steps: BrowserExtension.Browser?
    private let browsers = BrowserExtension.browsers

    private func oneClick(_ b: BrowserExtension.Browser) -> Bool {
        b.family == .firefox && BrowserExtension.signedForFirefox != nil
    }

    var body: some View {
        Form {
            Section {
                Toggle("Work with the Grammar Fixer browser extension", isOn: $on)
                    .onChange(of: on) { Settings.browserExtension = $0; Settings.notifyChanged() }
                Text(statusText).font(.footnote).foregroundStyle(.secondary)
                Text("Once the extension is seen in a browser, the app stops reading that browser while you type. If you remove the extension, turn this off to get the app's own underlines back.")
                    .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text("In browsers the extension checks text inside the page itself, so fixes replace only the word: links, lists and paragraphs stay as they are. Your text is checked on this Mac (127.0.0.1:\(String(Settings.dictationPort))), never sent anywhere.")
                    .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section("Install") {
                if browsers.isEmpty { Text("No supported browser found on this Mac.").foregroundStyle(.secondary) }
                ForEach(browsers) { b in
                    LabeledContent(b.name) {
                        Button(oneClick(b) ? "Install" : "Set up…") {
                            BrowserExtension.install(in: b)
                            steps = oneClick(b) ? nil : b
                        }
                    }
                }
                if let b = steps {
                    VStack(alignment: .leading, spacing: 6) {
                        if b.family == .chromium {
                            Text("1. On the page that opened in \(b.name), turn on **Developer mode**.")
                            Text("2. Drag the **BrowserExtension** folder from Finder onto that page.")
                            Text("That's all: later versions install by themselves.")
                        } else {
                            Text("1. On the page that opened in \(b.name), click **Load Temporary Add-on…**")
                            Text("2. Drag **manifest.json** from Finder into the file window, then click **Open**.")
                            Text("Firefox removes it when it quits: this version isn't signed by Mozilla yet.")
                        }
                        HStack {
                            Text("Page didn't open?").foregroundStyle(.secondary)
                            Button("Copy its address") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(BrowserExtension.page(b.family), forType: .string)
                            }
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                Text("Browsers don't let apps add extensions on their own, so the last step is always yours.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in statusText = BrowserExtension.status }
    }
}
