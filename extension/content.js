// Grammar Fixer for web pages: checks the focused text box through the Grammar Fixer app on this
// Mac, underlines mistakes, and fixes one word at a time in place (links, lists and paragraphs
// stay as they are; the page's own undo works).
(() => {
  const api = globalThis.browser ?? globalThis.chrome;
  // After an update the previous copy is still in the page, cut off from the extension: replace it.
  if (window.__grammarFixer?.alive()) return;
  window.__grammarFixer?.stop();
  let stopped = false;
  const alive = () => { try { return !stopped && !!api.runtime?.id; } catch { return false; } };
  const stop = () => { if (!stopped) { stopped = true; clearInterval(refreshTimer); setField(null); host?.remove(); } };
  window.__grammarFixer = { alive, stop };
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
      setField(siteDisabled ? null : editableRoot(deepActive()));
    }).catch(() => {});
  }
  loadSettings();
  api.storage.onChanged.addListener(loadSettings);

  async function send(op, body) {
    const r = await api.runtime.sendMessage({ op, body });
    if (!r?.ok) throw new Error(r?.error ?? "no answer");
    return r.data;
  }

  // ---------- Which boxes ----------

  function editableRoot(node) {
    let el = node?.nodeType === 1 ? node : node?.parentElement;
    if (!el || siteDisabled || stopped) return null;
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
    hideCard();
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
    hideCard(); // its issue's position is about to change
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
    // The open card stays only if its mistake is still there.
    if (cardIssue) {
      const c = cardIssue;
      cardIssue = issues.find((i) => i.start === c.start && i.length === c.length
        && i.suggestion === c.suggestion && i.message === c.message) ?? null;
      if (!cardIssue) hideCard();
    }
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
      :host { --bg: #fff; --fg: #1d1d1f; --soft: #5c5c63; --line: rgba(0,0,0,.1); --hover: rgba(0,0,0,.06);
        --accent: #0a5fe6; --accent-hover: #084fc2; }
      .u { position: fixed; height: 3px; pointer-events: none; background-repeat: repeat-x; background-size: 6px 3px; }
      .on { position: fixed; pointer-events: none; border-radius: 3px; opacity: .16; }
      .card { position: fixed; pointer-events: auto; width: 300px; max-width: calc(100vw - 16px); box-sizing: border-box;
        max-height: calc(100vh - 16px); overflow: auto; text-align: left; direction: ltr;
        font: 13px/1.4 -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; color: var(--fg);
        background: var(--bg); border: 1px solid var(--line); border-radius: 12px;
        box-shadow: 0 2px 6px rgba(0,0,0,.08), 0 12px 32px rgba(0,0,0,.18); }
      .head { display: flex; align-items: center; gap: 8px; padding: 10px 8px 0 14px; font-size: 12px; font-weight: 600; color: var(--soft); }
      .dot { width: 8px; height: 8px; border-radius: 50%; flex: none; }
      .head span:nth-child(2) { flex: 1; }
      .body { padding: 4px 14px 14px; }
      .msg { margin: 0 0 10px; overflow-wrap: anywhere; }
      .note { margin: 0; color: var(--soft); overflow-wrap: anywhere; }
      .foot { display: flex; gap: 4px; padding: 6px 8px; border-top: 1px solid var(--line); }
      button { font: inherit; border: 0; border-radius: 7px; padding: 5px 8px; cursor: pointer; background: none; color: var(--soft); }
      button:hover { background: var(--hover); color: var(--fg); }
      button:focus-visible { outline: 2px solid var(--accent); outline-offset: 1px; }
      button.fix { display: block; width: 100%; padding: 8px 12px; font-size: 14px; font-weight: 600; text-align: center;
        background: var(--accent); color: #fff; overflow-wrap: anywhere; }
      button.fix:hover { background: var(--accent-hover); color: #fff; }
      button.x { width: 26px; height: 26px; padding: 0; font-size: 17px; line-height: 1; }
      @media (prefers-color-scheme: dark) {
        :host { --bg: #2a2a2e; --fg: #f2f2f2; --soft: #b4b4bb; --line: rgba(255,255,255,.14); --hover: rgba(255,255,255,.1); }
      }
    </style><div class="lines"></div>`;
    layer = root.querySelector(".lines");
    host.__root = root;
    // Clicks on the card are not clicks on the page (some dialogs close on any click outside them),
    // and must not take focus out of the text box.
    host.addEventListener("mousedown", (e) => e.preventDefault());
    for (const t of ["pointerdown", "pointerup", "mousedown", "mouseup", "click", "dblclick"]) {
      host.addEventListener(t, (e) => e.stopPropagation());
    }
    document.documentElement.appendChild(host);
  }

  const COLORS = { red: "#e5484d", blue: "#0a7cff", purple: "#8e4ec6", orange: "#f08c00" };
  function colorFor(kind) {
    if (kind === "Spelling" || kind === "Typo") return COLORS.red;
    if (["Style", "Readability", "Enhancement", "Redundancy", "Formatting"].includes(kind)) return COLORS.blue;
    if (kind === "AI") return COLORS.purple;
    return COLORS.orange;
  }
  const KIND_NAMES = { Typo: "Spelling", BoundaryError: "Split or joined words", WordChoice: "Word choice",
    WordOrder: "Word order", Repetition: "Repeated word", Enhancement: "Improvement", AI: "AI suggestion",
    Miscellaneous: "Possible mistake" };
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
      hideCard();
      if (layer) layer.replaceChildren();
      return;
    }
    ensureLayer();
    const clip = visibleBox(field.el);
    const all = field.kind === "input" ? inputRects(field.el, issues) : richRects(issues);
    const frag = document.createDocumentFragment();
    issues.forEach((issue, n) => {
      // Only words whose underline is in the visible part of the box.
      const rects = (all[n] ?? []).filter((r) => r.width > 0 && r.bottom > clip.top && r.bottom <= clip.bottom + 2
        && r.right > clip.left && r.left < clip.right);
      if (!rects.length) return;
      hits.push({ rects, issue });
      for (const r of rects) {
        const left = Math.max(r.left, clip.left), width = Math.max(Math.min(r.right, clip.right) - left, 4);
        const add = (cls, top) => {
          const d = document.createElement("div");
          d.className = cls;
          d.style.left = `${left}px`;
          d.style.top = `${top}px`;
          d.style.width = `${width}px`;
          frag.appendChild(d);
          return d;
        };
        if (issue === cardIssue) { // the word the card is about
          const d = add("on", r.top);
          d.style.height = `${r.height}px`;
          d.style.background = colorFor(issue.kind);
        }
        add("u", r.bottom - 1).style.backgroundImage = wave(colorFor(issue.kind));
      }
    });
    layer.replaceChildren(frag);
    // The card follows its word when the page scrolls, and goes away with it.
    if (card) {
      const hit = hits.find((h) => h.issue === cardIssue);
      if (hit) placeCard(hit.rects); else hideCard();
    }
  }

  /** The part of the box on screen: inside the window and every scrolling container around it. */
  function visibleBox(el) {
    const c = { left: 0, top: 0, right: innerWidth, bottom: innerHeight };
    const cut = (r) => {
      c.left = Math.max(c.left, r.left); c.top = Math.max(c.top, r.top);
      c.right = Math.min(c.right, r.right); c.bottom = Math.min(c.bottom, r.bottom);
    };
    cut(el.getBoundingClientRect());
    for (let n = el; n && n !== document.body && n !== document.documentElement;) {
      if (getComputedStyle(n).position === "fixed") break; // not clipped by what's around it
      n = n.assignedSlot ?? n.parentElement ?? n.getRootNode().host;
      if (!n || n === document.body || n === document.documentElement) break;
      const o = getComputedStyle(n);
      if (/auto|scroll|hidden|clip/.test(o.overflowX + o.overflowY)) cut(n.getBoundingClientRect());
    }
    return c;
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
  const refreshTimer = setInterval(() => {
    if (!alive()) stop();
    else if (field && issues.length) draw();
  }, 500);

  // ---------- Card (opens on a click on an underlined word) ----------

  let cardIssue = null, downAt = null;

  const hitAt = (x, y) => hits.find((h) => h.rects.some((r) => x >= r.left - 1 && x <= r.right + 1
    && y >= r.top - 2 && y <= r.bottom + 4));

  addEventListener("mousedown", (e) => {
    if (e.target === host) return;
    downAt = [e.clientX, e.clientY];
    hideCard(); // a click anywhere else closes it
  }, true);

  addEventListener("click", (e) => {
    if (!field || e.target === host || e.button !== 0 || !e.composedPath().includes(field.el)) return;
    // Dragging to select text isn't a click on the word.
    if (!downAt || Math.hypot(e.clientX - downAt[0], e.clientY - downAt[1]) > 4) return;
    const { clientX: x, clientY: y } = e;
    drawNow(); // positions as of now
    const hit = hitAt(x, y);
    if (hit) showCard(hit);
  }, true);

  addEventListener("keydown", (e) => {
    if (!card || e.key !== "Escape") return;
    e.preventDefault(); // only close the card, not the page's dialog as well
    e.stopImmediatePropagation();
    hideCard();
  }, true);

  function showCard(hit) {
    hideCard();
    ensureLayer();
    const i = hit.issue, word = text.slice(i.start, i.start + i.length);
    cardIssue = i;
    const el = (tag, cls, txt) => {
      const n = document.createElement(tag);
      if (cls) n.className = cls;
      if (txt != null) n.textContent = txt;
      return n;
    };
    const button = (label, cls, fn) => {
      const b = el("button", cls, label);
      b.type = "button";
      // The issue as it is now: a re-check may have replaced the object since the card opened.
      b.addEventListener("click", () => { const now = cardIssue; hideCard(); if (now) fn(now); });
      return b;
    };
    const kind = KIND_NAMES[i.kind] ?? i.kind;
    card = el("div", "card");
    card.setAttribute("role", "dialog");
    card.setAttribute("aria-label", `${kind}: ${word}`);

    const head = el("div", "head"), dot = el("span", "dot");
    dot.style.background = colorFor(i.kind);
    const close = button("×", "x", () => {});
    close.setAttribute("aria-label", "Close");
    head.append(dot, el("span", "", kind), close);

    const body = el("div", "body");
    body.append(el("p", "msg", i.message || "Possible mistake"));
    if (typeof i.suggestion === "string") {
      if (field.kind === "rich" && splitsFormatting(i)) {
        // e.g. he<b>llo</b>: replacing it would merge the formatting; leave it to the user.
        body.append(el("p", "note", `Suggestion: ${i.suggestion || "remove it"}`));
      } else {
        const label = i.suggestion === "" ? `Remove “${word}”` : i.suggestion.trim() ? i.suggestion : "Replace with a space";
        body.append(button(label, "fix", (now) => applyIssue(now, word)));
      }
    } else {
      body.append(el("p", "note", "No suggestion for this one."));
    }

    const foot = el("div", "foot");
    foot.append(button("Ignore", "", (now) => {
      const key = ignoreKey(now, text);
      ignored.add(key);
      issues = issues.filter((x) => ignoreKey(x, text) !== key);
      draw();
    }));
    if (i.kind === "Spelling" || i.kind === "Typo") {
      foot.append(button("Add to dictionary", "", () => {
        send("add-word", { word }).then(() => scheduleCheck(300)).catch(() => {});
        issues = issues.filter((x) => text.slice(x.start, x.start + x.length) !== word);
        draw();
      }));
    }
    card.append(head, body, foot);
    host.__root.append(card);
    placeCard(hit.rects);
    draw(); // highlight the word
  }

  /** Below the word (above when there's no room), kept on screen. */
  function placeCard(rects) {
    const first = rects[0], last = rects[rects.length - 1];
    const cw = card.offsetWidth, ch = card.offsetHeight;
    let top = last.bottom + 8;
    if (top + ch > innerHeight - 8) top = first.top - ch - 8;
    card.style.left = `${Math.max(8, Math.min(last.left, innerWidth - cw - 8))}px`;
    card.style.top = `${Math.max(8, Math.min(top, innerHeight - ch - 8))}px`;
  }

  function splitsFormatting(i) {
    const r = domRange(readModel(field), i.start, i.start + i.length);
    return !r || (r.startContainer !== r.endContainer && r.startContainer.parentNode !== r.endContainer.parentNode);
  }

  function hideCard() {
    if (!card) return;
    card.remove();
    card = null; cardIssue = null;
    draw(); // drop the highlight
  }

  // ---------- Applying a fix ----------

  function applyIssue(i, word) {
    if (!field || !issues.includes(i)) return;
    const f = field, m = readModel(f);
    // Only the exact text the card was shown for.
    if (m.text !== text || m.text.slice(i.start, i.start + i.length) !== word) { scheduleCheck(0); return; }
    const { start, end, repl } = smallestEdit(i.start, word, i.suggestion);
    const expected = m.text.slice(0, start) + repl + m.text.slice(end);
    if (f.kind === "input") applyInput(f.el, start, end, repl, expected);
    else applyRich(f, m, start, end, repl, expected);
    // Re-check right away; the input event the page fires also shifts the remaining underlines.
    onEdited();
  }

  /** Only the letters that differ (recieve → receive: "ie" → "ei"), so bold, links and spans around
   *  the word are never emptied. Always at least one letter to replace. */
  function smallestEdit(start, word, repl) {
    let a = 0, b = 0;
    if (repl && !/[\ud800-\udfff]/.test(word + repl)) {
      const max = Math.min(word.length, repl.length);
      while (a < max && word[a] === repl[a]) a++;
      while (b < max - a && word[word.length - 1 - b] === repl[repl.length - 1 - b]) b++;
      if (a + b === word.length) { if (b) b--; else a--; }
    }
    return { start: start + a, end: start + word.length - b, repl: repl.slice(a, repl.length - b) };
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
      // Firefox drops the space after a bold/linked word that was replaced entirely: put it back.
      const at = start + repl.length, plain = (t) => t.replace(/\u00a0/g, " ");
      if (plain(expected)[at] === " " && plain(after.text) === plain(expected.slice(0, at) + expected.slice(at + 1))) {
        const gap = domRange(after, at, at);
        if (gap) {
          sel.removeAllRanges(); sel.addRange(gap);
          doc.execCommand("insertText", false, " ");
          after = readModel(f);
        }
      }
      if (caretOff != null && plain(after.text) === plain(expected)) {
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
