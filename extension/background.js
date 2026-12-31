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
    const data = await r.json();
    if (data.extensionVersion) updateTo(data.extensionVersion).catch(() => {});
    return data;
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

/** The app keeps the folder this extension was loaded from up to date: when it has a newer version,
 *  load it. Once per version, in case the extension was loaded from some other folder. Store and
 *  signed installs are left to the browser's own updates. */
let updating = false;
async function updateTo(version) {
  if (updating || !newer(version, api.runtime.getManifest().version)) return;
  updating = true;
  try {
    const { triedVersion } = await api.storage.local.get("triedVersion");
    if (triedVersion === version || (await api.management.getSelf()).installType !== "development") return;
    await api.storage.local.set({ triedVersion: version });
    api.runtime.reload();
  } finally {
    updating = false;
  }
}

function newer(a, b) {
  const x = String(a).split(".").map(Number), y = String(b).split(".").map(Number);
  for (let i = 0; i < 4; i++) if ((x[i] || 0) !== (y[i] || 0)) return (x[i] || 0) > (y[i] || 0);
  return false;
}

// Say hello when the browser starts or the extension is installed, so the app knows right away that
// web pages are handled here and doesn't read them through Accessibility.
const hello = () => { call("status").catch(() => {}); };
api.runtime.onStartup.addListener(hello);
api.runtime.onInstalled.addListener(async () => {
  hello();
  // Pages already open keep working after an install or update, without reloading them.
  for (const tab of await api.tabs.query({ url: ["http://*/*", "https://*/*"] })) {
    api.scripting.executeScript({ target: { tabId: tab.id, allFrames: true }, files: ["content.js"] }).catch(() => {});
  }
});
