// A fake `chrome` for running the real shared/background.js under node.
//
// boot() loads shared/heuristics.js and shared/background.js (and, for the
// Firefox flavour, media/media.js) into a fresh vm context whose `chrome` is a
// small in-memory double. Every call that matters to the handoff — pause,
// cookie lookup, native message, search, cancel, erase, resume, badge — is
// appended to `log` in order, so a test can assert on the sequence.
//
// The Chromium flavour deliberately has no `tabs`, `contextMenus` or
// `notifications` namespace: the Chrome manifest does not request them, so the
// worker must not touch them. Touching one throws at boot, which fails the test.

"use strict";

const vm = require("node:vm");
const fs = require("node:fs");
const path = require("node:path");

const ROOT = path.join(__dirname, "..");
const SHARED = path.join(ROOT, "shared");
const MEDIA = path.join(ROOT, "media");

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

let nextId = 0;
/** A downloads.DownloadItem as Chrome reports it at onCreated: a 50 MB zip. */
function item(o = {}) {
  const finalUrl = o.finalUrl || "https://cdn.example.com/files/archive.zip";
  return Object.assign({
    id: ++nextId,
    url: finalUrl,
    finalUrl,
    state: "in_progress",
    paused: false,
    mime: "application/zip",
    totalBytes: 50 * 1024 * 1024,
    filename: "",
    referrer: "https://site.example.com/page",
    incognito: false,
  }, o);
}

/**
 * host(payload) -> Promise<reply>. Default: answers { ok: true, version: 2 }.
 * Pass `host` to script the native host: resolve ok:false, reject, or never
 * settle.
 */
function boot({
  flavour = "chromium",
  host = async () => ({ ok: true, version: 2 }),
  local = {},
  session = {},
  granted = [],
} = {}) {
  const log = [];
  const listeners = {};
  const registered = [];
  const event = (name) => ({
    addListener: (fn) => {
      registered.push(name);
      (listeners[name] = listeners[name] || []).push(fn);
    },
  });

  const area = (store) => ({
    get: async (defaults) => {
      const out = Object.assign({}, defaults);
      for (const k of Object.keys(defaults || {})) {
        if (k in store) out[k] = JSON.parse(JSON.stringify(store[k]));
      }
      return out;
    },
    set: async (o) => { Object.assign(store, JSON.parse(JSON.stringify(o))); },
  });

  const downloads = new Map();
  const find = (id) => {
    const d = downloads.get(id);
    if (!d) throw new Error(`Invalid download id ${id}`);
    return d;
  };

  const chrome = {
    storage: { local: area(local), session: area(session), onChanged: event("storage.onChanged") },
    runtime: {
      id: "testextensionid",
      sendNativeMessage: async (name, payload) => {
        log.push(["native", payload.kind, payload.url || ""]);
        return host(payload);
      },
      onInstalled: event("runtime.onInstalled"),
      onStartup: event("runtime.onStartup"),
      onMessage: event("runtime.onMessage"),
      getURL: (p) => "chrome-extension://testextensionid/" + p,
      getManifest: () => ({ version: "1.5" }),
    },
    action: {
      setBadgeText: async ({ text }) => { log.push(["badge", text]); },
      setBadgeBackgroundColor: async () => {},
    },
    permissions: {
      contains: async (q) => (q.permissions || []).every((p) => granted.includes(p)),
      request: async () => false,
      remove: async () => true,
    },
    cookies: {
      getAll: async (q) => {
        log.push(["cookies.getAll", q.url]);
        return [{ name: "sid", value: "s3cr3t" }];
      },
    },
    downloads: {
      onCreated: event("downloads.onCreated"),
      pause: async (id) => {
        const d = find(id);
        log.push(["pause", id]);
        if (d.state !== "in_progress") throw new Error("Download must be in progress");
        d.paused = true;
      },
      resume: async (id) => {
        const d = find(id);
        log.push(["resume", id]);
        if (d.state !== "in_progress") throw new Error("Download must be in progress");
        d.paused = false;
      },
      search: async (q) => {
        log.push(["search", q.id]);
        const d = downloads.get(q.id);
        return d ? [Object.assign({}, d)] : [];
      },
      cancel: async (id) => {
        const d = find(id);
        log.push(["cancel", id]);
        if (d.state !== "in_progress") throw new Error("Download must be in progress");
        d.state = "interrupted";
      },
      erase: async ({ id }) => {
        const d = find(id);
        log.push(["erase", id, d.state]);
        downloads.delete(id);
        return [id];
      },
    },
  };

  if (flavour === "firefox") {
    chrome.tabs = { onRemoved: event("tabs.onRemoved"), query: async () => [] };
    chrome.contextMenus = {
      create: (m) => { log.push(["menu", m.id]); },
      removeAll: (cb) => { if (cb) cb(); },
      onClicked: event("contextMenus.onClicked"),
    };
    chrome.notifications = { create: async (o) => { log.push(["notify", o.title]); } };
    chrome.webRequest = { onBeforeRequest: event("webRequest.onBeforeRequest") };
  }

  // Timers resolve through the live globals at call time, so node:test mock
  // timers installed after boot still apply.
  const ctx = vm.createContext({
    chrome,
    console: { debug() {}, info() {}, warn() {}, error() {}, log() {} },
    setTimeout: (...a) => setTimeout(...a),
    clearTimeout: (...a) => clearTimeout(...a),
    navigator: { userAgent: "TestUA/1.0" },
    URL, Date, Promise, Map, Set, Object, Number, String, Array, JSON, Math, Error,
  });
  ctx.globalThis = ctx;
  const load = (dir, file) =>
    vm.runInContext(fs.readFileSync(path.join(dir, file), "utf8"), ctx, { filename: file });
  if (flavour === "firefox") {
    load(SHARED, "heuristics.js");
  } else {
    ctx.importScripts = (file) => load(SHARED, file);
  }
  load(SHARED, "background.js");
  if (flavour === "firefox") load(MEDIA, "media.js");

  /** Register `it` with the fake downloads list and fire onCreated for it. */
  async function create(it) {
    downloads.set(it.id, it);
    await Promise.all((listeners["downloads.onCreated"] || []).map((fn) => fn(it)));
  }

  /** Deliver a runtime message and wait for the async reply, if any. */
  function message(msg) {
    return new Promise((resolve) => {
      let async = false;
      for (const fn of listeners["runtime.onMessage"] || []) {
        if (fn(msg, {}, resolve) === true) async = true;
      }
      if (!async) resolve(undefined);
    });
  }

  return { log, listeners, registered, downloads, local, session, ctx, create, message };
}

module.exports = { boot, item, sleep };
