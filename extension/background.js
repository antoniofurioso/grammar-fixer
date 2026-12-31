// Relays requests from pages to the Grammar Fixer app on this Mac (127.0.0.1 only).
// Runs in the extension, so pages can't reach the app and the app can tell it's the extension.
const api = globalThis.browser ?? globalThis.chrome;
const OPS = new Set(["check", "add-word", "status"]);

async function port() {
  const { port } = await api.storage.local.get("port");
  const p = Number(port);
  return Number.isInteger(p) && p > 1024 && p < 65536 ? p : 11500;
}

async function call(op, body) {
  if (!OPS.has(op)) throw new Error("bad op");
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), op === "check" && body?.ai ? 60000 : 15000);
  try {
    const r = await fetch(`http://127.0.0.1:${await port()}/v1/browser/${op}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(body ?? {}),
      signal: ctrl.signal,
    });
    if (!r.ok) throw new Error(r.status === 403 ? "off" : `HTTP ${r.status}`);
    return await r.json();
  } finally {
    clearTimeout(timer);
  }
}

api.runtime.onMessage.addListener((msg, _sender, sendResponse) => {
  call(msg?.op, msg?.body)
    .then((data) => sendResponse({ ok: true, data }))
    .catch((e) => sendResponse({ ok: false, error: String(e?.message ?? e) }));
  return true; // answer asynchronously
});

// Say hello when the browser starts or the extension is installed, so the app knows right away that
// web pages are handled here and doesn't read them through Accessibility.
const hello = () => { call("status").catch(() => {}); };
api.runtime.onStartup.addListener(hello);
api.runtime.onInstalled.addListener(hello);
