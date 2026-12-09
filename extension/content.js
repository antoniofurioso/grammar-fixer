// Grammar Fixer for web pages: checks the focused text box through the Grammar Fixer app on this
// Mac, underlines mistakes, and fixes one word at a time in place (links, lists and paragraphs
// stay as they are; the page's own undo works).
(() => {
  if (window.__grammarFixerLoaded) return;
  window.__grammarFixerLoaded = true;
  const api = globalThis.browser ?? globalThis.chrome;
  // Google Docs draws its own text (canvas): nothing to underline here.
  if (location.hostname === "docs.google.com" && /^\/(document|presentation|spreadsheets)\//.test(location.pathname)) return;

  const MAX_CHARS = 20000;
  const CHECK_DELAY = 600;
  const BLOCK_TAGS = new Set(["ADDRESS", "ARTICLE", "ASIDE", "BLOCKQUOTE", "DD", "DIV", "DL", "DT", "FIELDSET",
    "FIGCAPTION", "FIGURE", "FOOTER", "FORM", "H1", "H2", "H3", "H4", "H5", "H6", "HEADER", "HR", "LI", "MAIN",
    "NAV", "OL", "P", "PRE", "SECTION", "TABLE", "TD", "TH", "TR", "UL"]);

  // ---------- Settings ----------

  let siteDisabled = false;
  function loadSettings() {
    api.storage.local.get("disabledHosts").then(({ disabledHosts }) => {
      siteDisabled = (disabledHosts ?? []).includes(location.hostname);
      if (siteDisabled) setField(null);
    }).catch(() => {});
  }
  loadSettings();
  api.storage.onChanged.addListener(loadSettings);

  function send(op, body) {
    return api.runtime.sendMessage({ op, body }).then((r) => {
      if (!r?.ok) throw new Error(r?.error ?? "no answer");
      return r.data;
    });
  }

  // ---------- Which boxes ----------

  function editableRoot(node) {
    let el = node?.nodeType === 1 ? node : node?.parentElement;
    if (!el || siteDisabled) return null;
    if (el.tagName === "TEXTAREA" || (el.tagName === "INPUT" && el.type === "text")) {
      if (el.readOnly || el.disabled) return null;
      return usable(el) ? el : null;
    }
    if (!el.isContentEditable) return null;
    while (el.parentElement?.isContentEditable) el = el.parentElement;
    // Contenteditable inside a shadow root: climb to its topmost editable host too.
    return usable(el) ? el : null;
  }

  function usable(el) {
    if (el.getAttribute("spellcheck") === "false") return false; // code editors, search-like boxes
    if (el.closest?.(".monaco-editor, .cm-editor, .ace_editor, .CodeMirror")) return false;
    const r = el.getBoundingClientRect();
    return r.width >= 40 && r.height >= 12;
  }

  // ---------- Text model ----------
  // Plain text of the box plus where each piece lives in the DOM. Line breaks between blocks are
  // added as "\n" (not in any DOM node), so issues never span them invisibly.

  function readModel(f) {
    if (f.kind === "input") return { text: f.el.value, segs: null, locked: [] };
    const segs = [], locked = [];
    let text = "";
    const brk = () => { if (text && !text.endsWith("\n")) text += "\n"; };
    const walk = (n, isLocked) => {
      for (let c = n.firstChild; c; c = c.nextSibling) {
        if (c.nodeType === 3) {
          const v = c.nodeValue;
          if (!v) continue;
          segs.push({ node: c, start: text.length, end: text.length + v.length });
          if (isLocked) locked.push([text.length, text.length + v.length]);
          text += v;
        } else if (c.nodeType === 1) {
          const tag = c.tagName;
          if (tag === "BR") { text += "\n"; continue; }
          if (tag === "SCRIPT" || tag === "STYLE" || tag === "TEMPLATE" || c.hidden) continue;
          if (tag === "IMG" || tag === "VIDEO" || tag === "CANVAS" || tag === "IFRAME") { text += "￼"; continue; }
          const block = BLOCK_TAGS.has(tag);
          if (block) brk();
          walk(c, isLocked || c.getAttribute("contenteditable") === "false"); // mentions, chips
          if (block) brk();
        }
      }
    };
    walk(f.el, false);
    return { text, segs, locked };
  }

  /** DOM point for a text offset. `isEnd`: the point ends a range (prefer the node before). */
  function domPoint(m, off, isEnd) {
    let fallback = null;
    for (const s of m.segs) {
      if (isEnd ? s.start < off && off <= s.end : s.start <= off && off < s.end) {
        return { node: s.node, offset: off - s.start };
      }
      if (s.end === off) fallback = s;
      if (s.start > off) break;
    }
    return fallback ? { node: fallback.node, offset: fallback.end - fallback.start } : null;
  }

  function domRange(m, start, end) {
    const a = domPoint(m, start, false);
    const b = start === end ? a : domPoint(m, end, true);
    if (!a || !b) return null;
    const r = document.createRange();
    try { r.setStart(a.node, a.offset); r.setEnd(b.node, b.offset); } catch { return null; }
    return r;
  }

  function offsetOf(m, node, off) {
    if (node?.nodeType !== 3) return null;
    const s = m.segs.find((s) => s.node === node);
    return s ? s.start + off : null;
  }

  // ---------- State ----------

  let field = null;          // { el, kind: "input" | "rich" }
  let text = "";             // text the issues refer to (shifted as the user types)
  let issues = [];           // { start, length, message, suggestion, kind, source }
  let checkTimer = 0, seq = 0, pingTimer = 0;
  const ignored = new Set();

  function setField(el) {
    if (field?.el === el) return;
    field = el ? { el, kind: el.isContentEditable ? "rich" : "input" } : null;
    issues = []; text = ""; seq++;
    clearTimeout(checkTimer);
    clearInterval(pingTimer);
    hideCard(true);
    draw();
    if (field) {
      scheduleCheck(50);
      // Tell the app every minute that this browser's boxes are handled here (no double underlines).
      pingTimer = setInterval(() => send("status").catch(() => {}), 60000);
    }
  }

  document.addEventListener("focusin", (e) => setField(editableRoot(e.composedPath()[0])), true);
  document.addEventListener("focusout", (e) => {
    // Clicking our card keeps focus (mousedown is cancelled), so leaving means really leaving.
    setTimeout(() => {
      const active = deepActive();
      if (field && !(active && (active === field.el || field.el.contains(active)))) setField(null);
    }, 0);
  }, true);
  document.addEventListener("input", (e) => {
    if (!field || !e.composedPath().includes(field.el)) return;
    onEdited();
  }, true);

  function deepActive() {
    let a = document.activeElement;
    while (a?.shadowRoot?.activeElement) a = a.shadowRoot.activeElement;
    return a;
  }

  function onEdited() {
    hideCard(true); // its issue's position is about to change
    const now = readModel(field).text;
    issues = shiftIssues(issues, text, now);
    text = now;
    draw();
    scheduleCheck(CHECK_DELAY);
  }

  /** Keeps issues before/after the edited part (moved), drops those it touched. */
  function shiftIssues(list, before, after) {
    if (before === after) return list;
    let p = 0;
    const max = Math.min(before.length, after.length);
    while (p < max && before[p] === after[p]) p++;
    let sb = before.length, sa = after.length;
    while (sb > p && sa > p && before[sb - 1] === after[sa - 1]) { sb--; sa--; }
    const delta = sa - sb;
    return list.flatMap((i) => {
      const end = i.start + i.length;
      if (end < p) return [i];
      if (i.start > sb) return [{ ...i, start: i.start + delta }];
      return [];
    });
  }

  function scheduleCheck(ms) {
    clearTimeout(checkTimer);
    checkTimer = setTimeout(check, ms);
  }

  async function check(ai = false) {
    if (!field) return;
    const f = field, mine = ++seq;
    const m = readModel(f);
    if (m.text.length > MAX_CHARS) { issues = []; text = m.text; draw(); return; }
    let data;
    try {
      // Same length: offsets stay valid.
      data = await send("check", { text: m.text.replace(/ /g, " "), ai });
    } catch {
      return; // app not running / turned off: show nothing
    }
    if (mine !== seq || field !== f) return;
    const now = readModel(f);
    if (now.text !== m.text) { scheduleCheck(CHECK_DELAY); return; }
    text = m.text;
    issues = clean(data.issues ?? [], m);
    draw();
    if (data.deep && !ai) check(true);
  }

  function clean(list, m) {
    const out = [];
    const sorted = [...list].sort((a, b) => a.start - b.start || b.length - a.length);
    for (const i of sorted) {
      const end = i.start + i.length;
      if (i.start < 0 || end > m.text.length) continue;
      if (m.locked.some(([a, b]) => i.start < b && end > a)) continue;
      if (/[\n￼]/.test(m.text.slice(i.start, end))) continue;
      if (ignored.has(ignoreKey(i, m.text))) continue;
      const prev = out[out.length - 1];
      if (prev && i.start < prev.start + Math.max(prev.length, 1)) continue; // overlapping: keep the first
      out.push(i);
    }
    return out;
  }

  const ignoreKey = (i, t) => t.slice(i.start, i.start + i.length).toLowerCase() + "\u0000" + i.message;

  // ---------- Drawing ----------

  let host = null, layer = null, card = null;

  function ensureLayer() {
    if (layer?.isConnected) return;
    host = document.createElement("grammar-fixer-layer");
    host.style.cssText = "all: initial; position: fixed; inset: 0; pointer-events: none; z-index: 2147483646;";
    const root = host.attachShadow({ mode: "closed" });
    root.innerHTML = `<style>
      .u { position: fixed; height: 3px; pointer-events: none; background-repeat: repeat-x; background-size: 6px 3px; }
      .card { position: fixed; pointer-events: auto; max-width: 340px; min-width: 200px; box-sizing: border-box;
        font: 13px/1.35 -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; color: #1d1d1f;
        background: #fff; border: 1px solid rgba(0,0,0,.12); border-radius: 10px; padding: 10px 12px;
        box-shadow: 0 8px 28px rgba(0,0,0,.18); }
      .msg { margin: 0 0 8px; color: #444; }
      .row { display: flex; flex-wrap: wrap; gap: 6px; }
      button { font: inherit; border: 0; border-radius: 6px; padding: 4px 10px; cursor: pointer; background: #f0f0f3; color: #1d1d1f; }
      button.fix { background: #0a66ff; color: #fff; font-weight: 600; }
      button:hover { filter: brightness(.95); }
      .src { margin-top: 8px; font-size: 11px; color: #999; }
      @media (prefers-color-scheme: dark) {
        .card { background: #2a2a2e; color: #f2f2f2; border-color: rgba(255,255,255,.12); }
        .msg { color: #ccc; } button { background: #3a3a40; color: #f2f2f2; } .src { color: #888; }
      }
    </style><div class="lines"></div>`;
    layer = root.querySelector(".lines");
    host.__root = root;
    document.documentElement.appendChild(host);
  }

  const COLORS = { red: "#e5484d", blue: "#0a7cff", purple: "#8e4ec6", orange: "#f08c00" };
  function colorFor(kind) {
    if (kind === "Spelling" || kind === "Typo") return COLORS.red;
    if (["Style", "Readability", "Enhancement", "Redundancy", "Formatting"].includes(kind)) return COLORS.blue;
    if (kind === "AI") return COLORS.purple;
    return COLORS.orange;
  }
  const wave = (c) => `url("data:image/svg+xml,${encodeURIComponent(
    `<svg xmlns='http://www.w3.org/2000/svg' width='6' height='3'><path d='M0 2.2 Q1.5 0.2 3 1.5 T6 0.8' fill='none' stroke='${c}' stroke-width='1.1'/></svg>`)}")`;

  let hits = []; // [{ rects, issue }]
  let drawQueued = false;

  function draw() {
    if (drawQueued) return;
    drawQueued = true;
    requestAnimationFrame(() => { drawQueued = false; drawNow(); });
  }

  function drawNow() {
    hits = [];
    if (!field || !issues.length || !field.el.isConnected) {
      if (layer) layer.replaceChildren();
      return;
    }
    ensureLayer();
    const box = field.el.getBoundingClientRect();
    const clip = { left: Math.max(box.left, 0), top: Math.max(box.top, 0),
      right: Math.min(box.right, innerWidth), bottom: Math.min(box.bottom, innerHeight) };
    const all = field.kind === "input" ? inputRects(field.el, issues) : richRects(issues);
    const frag = document.createDocumentFragment();
    issues.forEach((issue, n) => {
      const rects = (all[n] ?? []).filter((r) => r.width > 0 && r.bottom > clip.top && r.top < clip.bottom
        && r.right > clip.left && r.left < clip.right);
      if (!rects.length) return;
      hits.push({ rects, issue });
      for (const r of rects) {
        const d = document.createElement("div");
        d.className = "u";
        d.style.left = `${r.left}px`;
        d.style.top = `${r.bottom - 1}px`;
        d.style.width = `${Math.max(r.width, 4)}px`;
        d.style.backgroundImage = wave(colorFor(issue.kind));
        frag.appendChild(d);
      }
    });
    layer.replaceChildren(frag);
  }

  function richRects(list) {
    const m = readModel(field);
    if (m.text !== text) return [];
    return list.map((i) => {
      const r = domRange(m, i.start, i.start + i.length);
      return r ? [...r.getClientRects()] : [];
    });
  }

  // <textarea>/<input>: lay the text out in a hidden copy with the same styles to find word positions.
  const MIRROR = ["boxSizing", "width", "height", "borderTopWidth", "borderRightWidth", "borderBottomWidth",
    "borderLeftWidth", "borderStyle", "paddingTop", "paddingRight", "paddingBottom", "paddingLeft", "fontStyle",
    "fontVariant", "fontWeight", "fontStretch", "fontSize", "fontFamily", "lineHeight", "textAlign", "textTransform",
    "textIndent", "letterSpacing", "wordSpacing", "tabSize", "wordBreak", "overflowWrap", "direction"];

  function inputRects(el, list) {
    const cs = getComputedStyle(el);
    const m = document.createElement("div");
    for (const p of MIRROR) m.style[p] = cs[p];
    const area = el.tagName === "TEXTAREA";
    Object.assign(m.style, {
      position: "fixed", left: "0", top: "0", visibility: "hidden", pointerEvents: "none",
      whiteSpace: area ? "pre-wrap" : "pre", overflow: "hidden",
      overflowY: area && el.scrollHeight > el.clientHeight ? "scroll" : "hidden",
    });
    if (area && cs.overflowWrap === "normal" && cs.wordBreak === "normal") m.style.overflowWrap = "break-word";
    const spans = [];
    let pos = 0;
    for (const i of list) {
      m.append(document.createTextNode(el.value.slice(pos, i.start)));
      const s = document.createElement("span");
      s.textContent = el.value.slice(i.start, i.start + i.length) || "​";
      m.append(s);
      spans.push(s);
      pos = i.start + i.length;
    }
    m.append(document.createTextNode(el.value.slice(pos) + "​"));
    document.documentElement.appendChild(m);
    const base = m.getBoundingClientRect(), at = el.getBoundingClientRect();
    const dx = at.left - base.left - el.scrollLeft, dy = at.top - base.top - el.scrollTop;
    const out = spans.map((s) => [...s.getClientRects()].map((r) => new DOMRect(r.left + dx, r.top + dy, r.width, r.height)));
    m.remove();
    return out;
  }

  addEventListener("scroll", draw, { capture: true, passive: true });
  addEventListener("resize", draw, { passive: true });
  // Layout can move without events (editor grows, sidebar opens): refresh while there's something drawn.
  setInterval(() => { if (field && issues.length) draw(); }, 500);

  // ---------- Hover card ----------

  let cardIssue = null, hideTimer = 0, overCard = false;

  addEventListener("mousemove", (e) => {
    if (!hits.length || overCard) return;
    const hit = hits.find((h) => h.rects.some((r) => e.clientX >= r.left - 1 && e.clientX <= r.right + 1
      && e.clientY >= r.top - 2 && e.clientY <= r.bottom + 4));
    if (hit) { clearTimeout(hideTimer); if (hit.issue !== cardIssue) showCard(hit); }
    else if (card) { clearTimeout(hideTimer); hideTimer = setTimeout(() => hideCard(), 300); }
  }, { passive: true });

  function showCard(hit) {
    hideCard(true);
    ensureLayer();
    const i = hit.issue, word = text.slice(i.start, i.start + i.length);
    cardIssue = i;
    card = document.createElement("div");
    card.className = "card";
    const msg = document.createElement("p");
    msg.className = "msg";
    msg.textContent = i.message || "Possible mistake";
    const row = document.createElement("div");
    row.className = "row";
    const button = (label, cls, fn) => {
      const b = document.createElement("button");
      b.textContent = label;
      if (cls) b.className = cls;
      b.addEventListener("mousedown", (e) => e.preventDefault()); // keep focus in the text box
      b.addEventListener("click", (e) => { e.preventDefault(); fn(); });
      row.append(b);
    };
    if (typeof i.suggestion === "string") {
      if (field.kind === "rich" && splitsFormatting(i)) {
        // e.g. he<b>llo</b>: replacing it would merge the formatting; leave it to the user.
        const note = document.createElement("span");
        note.className = "src";
        note.textContent = `Suggestion: ${i.suggestion || "remove it"}`;
        row.append(note);
      } else {
        button(i.suggestion === "" ? `Remove “${word}”` : i.suggestion, "fix", () => { hideCard(true); applyIssue(i, word); });
      }
    }
    if (i.kind === "Spelling" || i.kind === "Typo") {
      button("Add to dictionary", "", () => {
        hideCard(true);
        send("add-word", { word }).then(() => scheduleCheck(300)).catch(() => {});
        issues = issues.filter((x) => text.slice(x.start, x.start + x.length) !== word);
        draw();
      });
    }
    button("Ignore", "", () => {
      ignored.add(ignoreKey(i, text));
      issues = issues.filter((x) => ignoreKey(x, text) !== ignoreKey(i, text));
      hideCard(true);
      draw();
    });
    const src = document.createElement("div");
    src.className = "src";
    src.textContent = `Grammar Fixer · ${i.source}`;
    card.append(msg, row, src);
    card.addEventListener("mouseenter", () => { overCard = true; clearTimeout(hideTimer); });
    card.addEventListener("mouseleave", () => { overCard = false; hideTimer = setTimeout(() => hideCard(), 300); });
    host.__root.append(card);
    // Below the word, kept on screen.
    const r = hit.rects[0], cw = card.offsetWidth, ch = card.offsetHeight;
    let top = r.bottom + 6;
    if (top + ch > innerHeight - 4) top = Math.max(4, r.top - ch - 6);
    card.style.left = `${Math.min(Math.max(4, r.left), innerWidth - cw - 4)}px`;
    card.style.top = `${top}px`;
  }

  function splitsFormatting(i) {
    const r = domRange(readModel(field), i.start, i.start + i.length);
    return !r || (r.startContainer !== r.endContainer && r.startContainer.parentNode !== r.endContainer.parentNode);
  }

  function hideCard(now) {
    clearTimeout(hideTimer);
    if (!now && overCard) return;
    card?.remove();
    card = null; cardIssue = null; overCard = false;
  }

  // ---------- Applying a fix ----------

  function applyIssue(i, word) {
    if (!field || !issues.includes(i)) return;
    const f = field, m = readModel(f);
    const start = i.start, end = i.start + i.length, repl = i.suggestion;
    // Only the exact text the card was shown for.
    if (m.text !== text || m.text.slice(start, end) !== word) { scheduleCheck(0); return; }
    const expected = m.text.slice(0, start) + repl + m.text.slice(end);
    if (f.kind === "input") applyInput(f.el, start, end, repl, expected);
    else applyRich(f, m, start, end, repl, expected);
    // Re-check right away; the input event the page fires also shifts the remaining underlines.
    onEdited();
  }

  function applyInput(el, start, end, repl, expected) {
    const caret = [el.selectionStart, el.selectionEnd];
    el.focus({ preventScroll: true });
    el.setSelectionRange(start, end);
    // insertText keeps the page's undo and frameworks (React…) see a normal edit.
    const before = el.value;
    const ok = repl ? document.execCommand("insertText", false, repl) : document.execCommand("delete");
    // Fallback only if the box ignored the command entirely (never on top of a change it made).
    if (!ok && el.value === before) {
      el.setRangeText(repl, start, end, "end");
      el.dispatchEvent(new InputEvent("input", { bubbles: true, inputType: "insertReplacementText", data: repl }));
    }
    const shift = (p) => (p >= end ? p + repl.length - (end - start) : Math.min(p, start + repl.length));
    if (caret[0] != null) el.setSelectionRange(shift(caret[0]), shift(caret[1]));
  }

  function applyRich(f, m, start, end, repl, expected) {
    const range = domRange(m, start, end);
    if (!range || range.toString() !== m.text.slice(start, end)) return;
    const doc = f.el.ownerDocument, sel = doc.getSelection();
    // Where the caret was, to put it back afterwards.
    const caretOff = sel.rangeCount ? offsetOf(m, sel.focusNode, sel.focusOffset) : null;
    f.el.focus({ preventScroll: true });
    sel.removeAllRanges();
    sel.addRange(range);
    let saw = false;
    const seen = () => { saw = true; };
    f.el.addEventListener("beforeinput", seen, true);
    f.el.addEventListener("input", seen, true);
    const ok = repl ? doc.execCommand("insertText", false, repl) : doc.execCommand("delete");
    f.el.removeEventListener("beforeinput", seen, true);
    f.el.removeEventListener("input", seen, true);
    // Editors like Lexical/ProseMirror update the page a moment later: wait before judging.
    setTimeout(() => {
      if (field !== f) return;
      let after = readModel(f);
      if (!ok && !saw && after.text === m.text) {
        // The editor ignored the command: hand it a paste of just the word (most editors accept that).
        const r2 = domRange(after, start, end);
        if (!r2 || r2.toString() !== m.text.slice(start, end)) return;
        const dt = new DataTransfer();
        dt.setData("text/plain", repl);
        sel.removeAllRanges(); sel.addRange(r2);
        f.el.dispatchEvent(new ClipboardEvent("paste", { clipboardData: dt, bubbles: true, cancelable: true }));
        after = readModel(f);
      }
      if (caretOff != null && after.text === expected) {
        const p = caretOff >= end ? caretOff + repl.length - (end - start) : caretOff <= start ? caretOff : start + repl.length;
        const c = domRange(after, p, p);
        if (c) { sel.removeAllRanges(); sel.addRange(c); }
      }
      if (field === f) onEdited();
    }, 80);
  }

  // Focus already inside a box when the script loads (last: everything above is set up).
  setField(editableRoot(deepActive()));
})();
