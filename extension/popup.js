const api = globalThis.browser ?? globalThis.chrome;
const $ = (id) => document.getElementById(id);
const ALL = { origins: ["<all_urls>"] };

function setStatus(cls, title, detail) {
  $("status").className = `status ${cls}`;
  $("statusTitle").textContent = title;
  $("statusDetail").textContent = detail;
}

async function refreshStatus() {
  let r = null;
  try { r = await api.runtime.sendMessage({ op: "status" }); } catch {}
  if (r?.ok && r.data.paused) setStatus("warn", "Paused", "Resume it from the Grammar Fixer menu bar icon.");
  else if (r?.ok && !r.data.underline) setStatus("warn", "Underlines are off", "Turn on “Underline while typing” in the app's menu.");
  else if (r?.ok) setStatus("ok", "Connected", "Click an underlined word to see the fix.");
  else if (r?.error === "off") setStatus("bad", "Browser support is off", "Turn it on in Grammar Fixer → Preferences → Browsers.");
  else setStatus("bad", "Can't reach the app", "Open Grammar Fixer on this Mac, then try again.");
}

async function init() {
  const [tab] = await api.tabs.query({ active: true, currentWindow: true });
  let host = "";
  try {
    const u = new URL(tab?.url ?? "");
    if (/^https?:$/.test(u.protocol)) host = u.hostname; // not the browser's own pages
  } catch {}
  $("host").textContent = host || "Not available on this page";
  const { disabledHosts = [], port } = await api.storage.local.get(["disabledHosts", "port"]);
  $("site").checked = !!host && !disabledHosts.includes(host);
  $("site").disabled = !host;
  $("site").addEventListener("change", async () => {
    const { disabledHosts: list = [] } = await api.storage.local.get("disabledHosts");
    const next = $("site").checked ? list.filter((h) => h !== host) : [...new Set([...list, host])];
    await api.storage.local.set({ disabledHosts: next });
  });
  $("port").value = port ?? "";
  $("port").addEventListener("change", async () => {
    const p = Number($("port").value);
    if (Number.isInteger(p) && p > 1024 && p < 65536) await api.storage.local.set({ port: p });
    else if (!$("port").value) await api.storage.local.remove("port");
    refreshStatus();
  });
  // Firefox may ask the user to grant site access separately.
  if (api.permissions?.contains && !(await api.permissions.contains(ALL))) {
    $("grant").hidden = false;
    $("grantBtn").addEventListener("click", async () => {
      if (await api.permissions.request(ALL)) $("grant").hidden = true;
    });
  }
  refreshStatus();
}

init();
