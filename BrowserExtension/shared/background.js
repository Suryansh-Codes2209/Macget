// MacGet Download Capture — background service worker / event page.
//
// One job: when the user starts a real file download, offer it to the MacGet
// app, and let the browser drop its own copy only once the app has taken it.
//
//   1. captureDecision() (heuristics.js) decides whether this is a file download
//      at all. Pages, images, page assets and small files stay in the browser.
//   2. burstGate() skips duplicates and runaway bursts. It never turns capture off.
//   3. The download is paused straight away, then offered to the native host,
//      which answers ok only after the app has accepted it.
//   4. ok and still in progress: cancel and erase the browser's copy.
//      Anything else (refused, host missing, no answer in 5 s): resume it.
//
// State that must outlive a worker restart (the gate, connection health) lives
// in storage.session. The worker never contacts the host on start-up; only the
// popup and options page ask for a health check.
//
// Promise-based API root (`browser`/`chrome`) so one file works on Chromium
// browsers and Firefox. Pure logic lives in heuristics.js — Chrome pulls it in
// with importScripts, Firefox lists it in background.scripts.

if (typeof importScripts === "function" && typeof captureDecision === "undefined") {
  importScripts("heuristics.js");
}

const api = globalThis.browser || globalThis.chrome;
const HOST = "com.suryansh.macget";

// Settings the user controls. Deliberately excludes `history` — this object is
// read on every single download.
const DEFAULTS = {
  enabled: true,
  denylist: [],
  minSizeBytes: DEFAULT_MIN_SIZE_BYTES,
  badgeEnabled: true,
};

// Optional modules loaded after this file (Firefox only) register extra setting
// defaults here, so getConfig() reads them without core knowing what they are.
const EXTRA_DEFAULTS = (globalThis.MACGET_EXTRA_DEFAULTS = globalThis.MACGET_EXTRA_DEFAULTS || {});

const HISTORY_KEY = "history";
const HISTORY_CAP = 20;

// Host budget 3.5 s + 0.5 s grace + process spawn.
const HANDOFF_TIMEOUT_MS = 5000;
const HEALTH_TTL_MS = 30000;
const BADGE_FLASH_MS = 3000;
const BADGE_OK = "#17602F";   // Moon haze success ink; white badge text 7.6:1
const BADGE_BAD = "#9E2A20";  // Moon haze error ink; white badge text 7.5:1

const sessionArea = api.storage.session || api.storage.local;

// ---- shared helpers --------------------------------------------------------

async function getConfig() {
  const wanted = Object.assign({}, DEFAULTS, EXTRA_DEFAULTS);
  try {
    return await api.storage.local.get(wanted);
  } catch (_) {
    return wanted;
  }
}

/**
 * Serialise read-modify-write cycles on one storage area. Two downloads
 * arriving together would otherwise both read the same gate state and both
 * get through.
 */
function serialized() {
  let chain = Promise.resolve();
  return (fn) => {
    const run = chain.then(fn, fn);
    chain = run.catch(() => {});
    return run;
  };
}

const withGate = serialized();

/** Run burstGate() over the session-stored state and persist the result. */
function passGate(url) {
  return withGate(async () => {
    let state = {};
    try { state = (await sessionArea.get({ gate: {} })).gate || {}; } catch (_) {}
    const result = burstGate(state, url, Date.now());
    try { await sessionArea.set({ gate: result.state }); } catch (_) {}
    return result;
  });
}

/** True when the user granted cookie access (optional on Chrome, required on Firefox). */
async function cookiesGranted() {
  if (!api.cookies || !api.permissions) return false;
  try {
    return await api.permissions.contains({ permissions: ["cookies"] });
  } catch (_) {
    return false;
  }
}

async function cookieHeaderFor(url) {
  if (!(await cookiesGranted())) return "";
  try {
    const cookies = await api.cookies.getAll({ url });
    return cookies.map((c) => `${c.name}=${c.value}`).join("; ");
  } catch (_) {
    return "";
  }
}

// ---- health ----------------------------------------------------------------

async function readHealth() {
  try {
    const stored = await sessionArea.get({ health: null });
    if (stored.health) return stored.health;
  } catch (_) {}
  return { state: "unknown", checkedAt: 0, lastError: null, hostVersion: null };
}

async function writeHealth(health) {
  try { await sessionArea.set({ health }); } catch (_) {}
  await refreshBadge(health);
  return health;
}

/**
 * Ask the host whether it is there. The host answers a `kind:"ping"` message
 * without writing an inbox file and without launching MacGet — opening the
 * popup must not start the app. Called only from the popup and options page.
 */
async function pingHost(force) {
  const current = await readHealth();
  const now = Date.now();
  if (!force && current.state !== "unknown" && now - current.checkedAt < HEALTH_TTL_MS) {
    return current;
  }
  try {
    const reply = await sendWithTimeout({ kind: "ping" }, HANDOFF_TIMEOUT_MS);
    return writeHealth({
      state: "connected",
      checkedAt: now,
      lastError: null,
      hostVersion: reply && reply.version ? reply.version : null,
    });
  } catch (e) {
    return writeHealth({
      state: "unreachable",
      checkedAt: now,
      lastError: (e && e.message) || String(e),
      hostVersion: null,
    });
  }
}

/** sendNativeMessage raced against a timer; rejects on timeout. */
function sendWithTimeout(payload, ms) {
  let timer;
  const timeout = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error(`MacGet did not answer within ${ms / 1000} s.`)), ms);
  });
  return Promise.race([api.runtime.sendNativeMessage(HOST, payload), timeout])
    .finally(() => clearTimeout(timer));
}

/**
 * Offer one payload to the app. The single choke point for native messaging:
 * every capture path goes through here, so health and the badge stay
 * consistent. Resolves `{ ok, reason?, error? }`; never rejects.
 */
async function sendToMacget(payload) {
  try {
    const response = await sendWithTimeout(payload, HANDOFF_TIMEOUT_MS);
    const current = await readHealth();
    if (current.state !== "connected") {
      await writeHealth({
        state: "connected",
        checkedAt: Date.now(),
        lastError: null,
        hostVersion: (response && response.version) || current.hostVersion || null,
      });
    }
    return {
      ok: !!(response && response.ok),
      reason: response && response.reason,
    };
  } catch (e) {
    const message = (e && e.message) || String(e);
    await writeHealth({ state: "unreachable", checkedAt: Date.now(), lastError: message, hostVersion: null });
    console.warn("MacGet: native host unavailable:", message);
    return { ok: false, error: message };
  }
}

// ---- badge -----------------------------------------------------------------

const action = api.action || api.browserAction;
let badgeFlashTimer = null;

async function setBadge(text, color) {
  if (!action) return;
  try {
    await action.setBadgeText({ text });
    if (text && color) await action.setBadgeBackgroundColor({ color });
  } catch (_) {}
}

/** Steady-state badge: "!" while the host is unreachable, otherwise clear. */
async function refreshBadge(health) {
  const cfg = await getConfig();
  if (!cfg.badgeEnabled) return setBadge("", null);
  if (badgeFlashTimer) return; // a flash is showing; it settles back here
  const h = health || (await readHealth());
  if (h.state === "unreachable") return setBadge("!", BADGE_BAD);
  return setBadge("", null);
}

/**
 * Flash the outcome of one handoff. setTimeout does not survive worker
 * eviction, so a flash can outlive its timer — refreshBadge() runs on worker
 * start, which settles any badge left stranded that way.
 */
async function flashBadge(ok) {
  const cfg = await getConfig();
  if (!cfg.badgeEnabled) return;
  await setBadge(ok ? "✓" : "!", ok ? BADGE_OK : BADGE_BAD);
  if (badgeFlashTimer) clearTimeout(badgeFlashTimer);
  badgeFlashTimer = setTimeout(async () => {
    badgeFlashTimer = null;
    await refreshBadge();
  }, BADGE_FLASH_MS);
}

// ---- history ---------------------------------------------------------------

const withHistory = serialized();

function recordHistory(entry) {
  return withHistory(async () => {
    try {
      const stored = await api.storage.local.get({ [HISTORY_KEY]: [] });
      const next = pushHistory(stored[HISTORY_KEY], entry, HISTORY_CAP);
      await api.storage.local.set({ [HISTORY_KEY]: next });
    } catch (_) {}
  });
}

// ---- file downloads --------------------------------------------------------

/** True when the download is still running, per a fresh lookup. */
async function stillInProgress(id) {
  try {
    const [current] = await api.downloads.search({ id });
    return !!current && current.state === "in_progress";
  } catch (_) {
    return false;
  }
}

async function handleCreated(item) {
  const cfg = await getConfig();
  if (!cfg.enabled) return;
  if (!captureDecision(item, cfg).capture) return;

  const url = item.finalUrl || item.url;
  if (!(await passGate(url)).allow) return;

  // Pause before anything slow, so a small file cannot finish in the browser
  // while the app is deciding. If it already finished, leave it alone.
  try {
    await api.downloads.pause(item.id);
  } catch (_) {
    return;
  }

  const host = hostnameOf(url);
  const size = item.totalBytes > 0 ? item.totalBytes : (item.fileSize > 0 ? item.fileSize : 0);
  // Chrome usually has no filename yet at onCreated. Send none rather than the
  // URL's last segment; the app resolves it from Content-Disposition.
  const filename = item.filename ? item.filename.split(/[\\/]/).pop() : undefined;
  const cookie = await cookieHeaderFor(url);

  const payload = {
    kind: "file",
    url,
    originalURL: item.url || undefined,
    filename: filename || undefined,
    referer: item.referrer || undefined,
    userAgent: navigator.userAgent,
    cookie: cookie || undefined,
    mimeType: item.mime || undefined,
    totalBytes: size > 0 ? size : undefined,
    origin: host || undefined,
  };

  const result = await sendToMacget(payload);

  // Drop the browser's copy only when the app took it AND the item is still
  // running. A completed item is never erased: its file is on disk.
  let handedOff = false;
  if (result.ok && (await stillInProgress(item.id))) {
    try {
      await api.downloads.cancel(item.id);
      handedOff = true;
      await api.downloads.erase({ id: item.id });
    } catch (_) { /* best-effort cleanup */ }
  }
  if (!handedOff) {
    try { await api.downloads.resume(item.id); } catch (_) { /* finished or gone */ }
  }

  await recordHistory({
    kind: "file",
    url,
    filename: filename || url,
    host,
    at: Date.now(),
    ok: handedOff,
    bytes: size > 0 ? size : undefined,
  });
  await flashBadge(handedOff);
}

api.downloads.onCreated.addListener(handleCreated);

// ---- messaging -------------------------------------------------------------

/**
 * message type -> (msg, sender, sendResponse, tabId) => truthy for an async
 * reply, matching the onMessage contract. Optional modules register here.
 */
const MESSAGE_HANDLERS = (globalThis.MACGET_MESSAGE_HANDLERS = globalThis.MACGET_MESSAGE_HANDLERS || {});

api.runtime.onMessage.addListener((msg, sender, sendResponse) => {
  if (!msg || !msg.type) return;
  const tabId = sender && sender.tab ? sender.tab.id : undefined;

  if (msg.type === "macget-health") {
    pingHost(msg.force === true)
      .then(sendResponse)
      .catch(async () => sendResponse(await readHealth()));
    return true; // async reply
  }
  const handler = MESSAGE_HANDLERS[msg.type];
  return handler ? handler(msg, sender, sendResponse, tabId) : undefined;
});

// ---- startup ---------------------------------------------------------------
// Settle any badge stranded by a worker eviction mid-flash. No host contact.
refreshBadge();
