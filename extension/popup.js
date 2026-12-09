const api = globalThis.browser ?? globalThis.chrome;
const $ = (id) => document.getElementById(id);
const ALL = { origins: ["<all_urls>"] };

async function refreshStatus() {
  const s = $("status");
  try {
    const r = await api.runtime.sendMessage({ op: "status" });
    if (r?.ok) {
      s.className = "status ok";
      s.textContent = r.data.paused ? "Connected — Grammar Fixer is paused" :
        r.data.underline ? "Connected to Grammar Fixer ✓" : "Connected — underlines are off in the app";
    } else if (r?.error === "off") {
      s.className = "status bad";
      s.textContent = "Browser support is off: Grammar Fixer → Preferences → Browsers.";
    } else {
      s.className = "status bad";
      s.textContent = "Can't reach the Grammar Fixer app. Is it running?";
    }
  } catch {
    s.className = "status bad";
    s.textContent = "Can't reach the Grammar Fixer app. Is it running?";
  }
}

async function init() {
  const [tab] = await api.tabs.query({ active: true, currentWindow: true });
  let host = "";
  try { host = new URL(tab?.url ?? "").hostname; } catch {}
  $("host").textContent = host || "this site";
  const { disabledHosts = [], port } = await api.storage.local.get(["disabledHosts", "port"]);
  $("site").checked = !disabledHosts.includes(host);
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
