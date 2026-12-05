// MacGet options page. Persists to storage.local; the background worker reads
// the same keys on each capture. Uses the promise-based API root so one file
// works on Chrome, Edge, Brave, and Firefox.

const api = globalThis.browser || globalThis.chrome;
const HOST_NAME = "com.suryansh.macget";

const DEFAULTS = {
  enabled: true,
  denylist: [],
  minSizeBytes: 1024 * 1024,
  badgeEnabled: true,
};

// Cookie access is optional on Chrome (granted from the toggle below) and
// required on Firefox. Read the manifest rather than sniffing the browser.
const COOKIE_PERMISSIONS = { permissions: ["cookies"], origins: ["<all_urls>"] };

/**
 * Optional settings sections contributed by a feature module whose markup was
 * inserted into this page at build time. Each entry is
 * `{ defaults, load(cfg), collect(), fields }`; the module registers itself
 * before this script runs, so core never names what the section contains.
 */
const EXTRA_SECTIONS = (globalThis.MACGET_OPTION_SECTIONS = globalThis.MACGET_OPTION_SECTIONS || []);

function allDefaults() {
  const out = Object.assign({}, DEFAULTS);
  for (const section of EXTRA_SECTIONS) Object.assign(out, section.defaults || {});
  return out;
}

const $ = (id) => document.getElementById(id);

// ---- helpers ----------------------------------------------------------------

let toastTimer;
function flashSaved() {
  const t = $("saved");
  t.classList.add("show");
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => t.classList.remove("show"), 1100);
}

/** One host per line, trimmed, lowercased, de-duplicated, blanks dropped. */
function parseHostList(text) {
  const seen = new Set();
  return text
    .split("\n")
    .map((s) => s.trim().toLowerCase().replace(/^https?:\/\//, "").replace(/\/.*$/, ""))
    .filter((s) => s && !seen.has(s) && seen.add(s));
}

function reflectStatus(enabled, health) {
  const pill = $("statusPill");
  const hero = $("hero");
  let state = "connected";
  let label = "Active";

  if (!enabled) {
    state = "paused";
    label = "Paused";
  } else if (health && health.state === "unreachable") {
    state = "unreachable";
    label = "Not connected";
  }

  hero.dataset.state = state;
  pill.textContent = label;
  pill.classList.toggle("off", state === "paused");
  pill.classList.toggle("bad", state === "unreachable");
}

// ---- load / save ------------------------------------------------------------

async function load() {
  const cfg = await api.storage.local.get(allDefaults());

  $("enabled").checked = !!cfg.enabled;
  $("minSize").value = cfg.minSizeBytes > 0 ? Math.round(cfg.minSizeBytes / (1024 * 1024)) : 0;
  $("badge").checked = cfg.badgeEnabled !== false;
  $("denylist").value = (cfg.denylist || []).join("\n");

  for (const section of EXTRA_SECTIONS) {
    if (section.load) section.load(cfg);
  }

  const manifest = api.runtime.getManifest();
  $("version").textContent = manifest.version;
  $("factHost").textContent = HOST_NAME;
  $("factId").textContent = api.runtime.id;

  await loadCookieToggle(manifest);

  reflectStatus(!!cfg.enabled, null);
  refreshHealthFacts(false);
}

async function loadCookieToggle(manifest) {
  const toggle = $("cookies");
  const optional = (manifest.optional_permissions || []).includes("cookies");
  if (!optional) {
    toggle.checked = true;
    toggle.disabled = true;
    $("cookiesHint").textContent = "Always on in Firefox.";
    return;
  }
  try {
    toggle.checked = await api.permissions.contains(COOKIE_PERMISSIONS);
  } catch (_) {
    toggle.checked = false;
  }
}

async function save() {
  const mb = parseInt($("minSize").value, 10);

  const payload = {
    enabled: $("enabled").checked,
    minSizeBytes: Number.isFinite(mb) && mb >= 0 ? mb * 1024 * 1024 : DEFAULTS.minSizeBytes,
    badgeEnabled: $("badge").checked,
    denylist: parseHostList($("denylist").value),
  };
  for (const section of EXTRA_SECTIONS) {
    if (section.collect) Object.assign(payload, section.collect());
  }

  await api.storage.local.set(payload);

  reflectStatus($("enabled").checked, lastHealth);
  flashSaved();
}

// ---- diagnostics ------------------------------------------------------------

let lastHealth = null;

function renderHealthFacts(health) {
  lastHealth = health;
  const result = $("pingResult");
  const error = $("factError");

  if (!health || health.state === "unknown") {
    result.textContent = "Not checked yet.";
    result.className = "diag-result";
  } else if (health.state === "connected") {
    const v = health.hostVersion ? ` (host v${health.hostVersion})` : "";
    result.textContent = `Connected${v}.`;
    result.className = "diag-result ok";
  } else {
    result.textContent = "Not connected.";
    result.className = "diag-result bad";
  }

  if (health && health.lastError) {
    error.textContent = health.lastError;
    error.className = "";
  } else {
    error.textContent = "None";
    error.className = "muted";
  }

  reflectStatus($("enabled").checked, health);
}

async function refreshHealthFacts(force) {
  try {
    const health = await api.runtime.sendMessage({ type: "macget-health", force: !!force });
    renderHealthFacts(health);
  } catch (_) {
    renderHealthFacts({
      state: "unreachable",
      lastError: "The extension's background worker isn't responding. Reload the extension.",
    });
  }
}

$("ping").addEventListener("click", async (e) => {
  const button = e.currentTarget;
  button.disabled = true;
  $("pingResult").textContent = "Checking…";
  $("pingResult").className = "diag-result";
  try {
    await refreshHealthFacts(true);
  } finally {
    button.disabled = false;
  }
});

$("clearHistory").addEventListener("click", async () => {
  await api.storage.local.set({ history: [] });
  flashSaved();
});

// ---- wiring -----------------------------------------------------------------

// The popup can flip `enabled` while this page is open; keep up.
api.storage.onChanged.addListener((changes, area) => {
  if (area === "local" && changes.enabled) {
    $("enabled").checked = !!changes.enabled.newValue;
    reflectStatus(!!changes.enabled.newValue, lastHealth);
  }
  if (changes.health && changes.health.newValue) renderHealthFacts(changes.health.newValue);
});

// The permission request must be the first thing the change handler does:
// Chrome only grants it while the click that triggered it is still live.
$("cookies").addEventListener("change", async (e) => {
  const toggle = e.currentTarget;
  try {
    if (toggle.checked) {
      toggle.checked = await api.permissions.request(COOKIE_PERMISSIONS);
    } else {
      await api.permissions.remove(COOKIE_PERMISSIONS);
    }
    flashSaved();
  } catch (_) {
    toggle.checked = !toggle.checked;
  }
});

const FIELDS = [
  "enabled", "minSize", "badge", "denylist",
].concat(...EXTRA_SECTIONS.map((section) => section.fields || []));

FIELDS.forEach((id) => $(id).addEventListener("change", save));

document.addEventListener("DOMContentLoaded", load);
