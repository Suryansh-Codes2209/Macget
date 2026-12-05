// MacGet media capture — FIREFOX ONLY. Never packaged for Chrome.
//
// Loaded after shared/background.js, in the same global scope, so it can call
// the core helpers directly (sendToMacget, recordHistory, flashBadge,
// getConfig, passGate, cookieHeaderFor, hostnameOf).
//
// It registers itself through the core's two extension points rather than the
// core branching on a media kind:
//
//   MACGET_EXTRA_DEFAULTS   extra settings keys getConfig() should read
//   MACGET_MESSAGE_HANDLERS type -> onMessage handler
//
// Context menus, tab teardown and notifications exist only for this module, so
// they live here too: the core requests none of those permissions.
//
// The core has no media-shaped seam and no idea this file exists. That is
// deliberate: the Chrome package must contain no extraction code, and absence
// is easier to prove than intent. See docs/superpowers/specs/
// 2026-07-31-chrome-safe-extension-split-design.md.

"use strict";

// ---- settings ---------------------------------------------------------------

Object.assign(globalThis.MACGET_EXTRA_DEFAULTS, {
  showVideoButton: true,
  videoButtonCorner: "top-right",
  videoButtonHiddenHosts: [],
});

// ---- HLS/DASH sniffing ------------------------------------------------------
// Best-effort hints for the extractor, kept per tab.

const sniffedByTab = new Map();
const MANIFEST_RE = /\.(m3u8|mpd)(\?|$)/i;

try {
  api.webRequest.onBeforeRequest.addListener(
    (details) => {
      if (details.type === "main_frame") {
        // New page load in this tab — reset its sniffed manifests.
        if (details.tabId >= 0) sniffedByTab.delete(details.tabId);
        return;
      }
      if (details.tabId < 0 || !MANIFEST_RE.test(details.url)) return;
      let set = sniffedByTab.get(details.tabId);
      if (!set) { set = new Set(); sniffedByTab.set(details.tabId, set); }
      set.add(details.url);
      if (set.size > 20) set.delete(set.values().next().value); // cap memory
    },
    { urls: ["<all_urls>"] }
  );
} catch (e) {
  console.warn("MacGet: webRequest sniffing unavailable:", e && e.message);
}

// ---- tab teardown, notifications, context menus -----------------------------

api.tabs.onRemoved.addListener((tabId) => sniffedByTab.delete(tabId));

async function notify(title, message) {
  if (!api.notifications) return;
  try {
    await api.notifications.create({
      type: "basic",
      iconUrl: api.runtime.getURL("icons/icon-128.png"),
      title,
      message,
    });
  } catch (_) {}
}

const MENUS = [
  { id: "macget-media", title: "Download media with MacGet", contexts: ["video", "audio"] },
  { id: "macget-page", title: "Send this page's video to MacGet", contexts: ["page"] },
];

/**
 * Firefox's contextMenus.removeAll returns a Promise and ignores the callback;
 * Chrome's takes a callback. Handle both and guard against running twice.
 */
function installMenus() {
  if (!api.contextMenus) return;
  let created = false;
  const create = () => {
    if (created) return;
    created = true;
    for (const m of MENUS) {
      try { api.contextMenus.create(m); } catch (_) {}
    }
  };
  try {
    const pending = api.contextMenus.removeAll(create);
    if (pending && typeof pending.then === "function") pending.then(create, create);
  } catch (_) {
    create();
  }
}

api.runtime.onInstalled.addListener(installMenus);
if (api.runtime.onStartup) api.runtime.onStartup.addListener(installMenus);

if (api.contextMenus) {
  api.contextMenus.onClicked.addListener(async (info, tab) => {
    if (info.menuItemId !== "macget-media" && info.menuItemId !== "macget-page") return;
    const tabId = tab && tab.id != null ? tab.id : undefined;
    await captureMedia(info.pageUrl, { title: tab && tab.title, tabId });
  });
}

// ---- capture ----------------------------------------------------------------

/**
 * Send one page to Macget for extraction.
 *
 * Carries its own history / notify wrapper. The duplication is the point: it
 * keeps every media-specific line inside this file.
 */
async function captureMedia(pageUrl, { title, tabId } = {}) {
  if (!isCapturable(pageUrl)) {
    return { ok: false, error: "MacGet can only download http and https links." };
  }

  const gate = await passGate(pageUrl);
  if (!gate.allow) {
    return {
      ok: false,
      error: gate.reason === "duplicate"
        ? "Already sent to MacGet a moment ago."
        : "Too many downloads at once. Try again in a few seconds.",
    };
  }

  const host = hostnameOf(pageUrl);
  const cookie = await cookieHeaderFor(pageUrl);
  const manifests = (tabId != null && sniffedByTab.has(tabId))
    ? Array.from(sniffedByTab.get(tabId))
    : [];

  const payload = {
    kind: "media",
    url: pageUrl,
    pageURL: pageUrl,
    title: title || undefined,
    referer: pageUrl,
    userAgent: navigator.userAgent,
    cookie: cookie || undefined,
    origin: host || undefined,
  };
  if (manifests.length) payload.manifestURLs = manifests;

  const result = await sendToMacget(payload);

  await recordHistory({
    kind: "media",
    url: pageUrl,
    filename: title || pageUrl,
    host,
    at: Date.now(),
    ok: result.ok,
  });

  if (result.ok) {
    await flashBadge(true);
    await notify("Sent to MacGet", title || host || pageUrl);
    return { ok: true };
  }
  await flashBadge(false);
  return {
    ok: false,
    error: result.error
      ? "MacGet isn't connected. Turn on Browser integration in MacGet → Settings."
      : "MacGet didn't take it. Turn on Download videos in MacGet → Settings.",
  };
}

// ---- registration -----------------------------------------------------------

Object.assign(globalThis.MACGET_MESSAGE_HANDLERS, {
  "macget-media": (msg, sender, sendResponse, tabId) => {
    captureMedia(msg.pageUrl, { title: msg.title, tabId })
      .then(sendResponse)
      .catch((e) => sendResponse({ ok: false, error: String(e) }));
    return true; // async reply
  },

  "macget-video-prefs": (msg, sender, sendResponse) => {
    getConfig()
      .then((cfg) => sendResponse({
        showVideoButton: cfg.showVideoButton !== false,
        corner: cfg.videoButtonCorner || "top-right",
        hidden: matchesHost(msg.host || "", cfg.videoButtonHiddenHosts || []),
      }))
      .catch(() => sendResponse({ showVideoButton: true, corner: "top-right", hidden: false }));
    return true;
  },
});
