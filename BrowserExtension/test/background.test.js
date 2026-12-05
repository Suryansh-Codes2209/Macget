// Behaviour of the download handoff in shared/background.js, run against a fake
// `chrome` (test/harness.js). Each test boots a fresh worker.
//
// The invariants pinned here: a download is paused before anything slow
// happens; the browser's copy is cancelled only after MacGet has accepted it
// and only while it is still in progress; on any other outcome the browser
// keeps it and resumes.

"use strict";

const test = require("node:test");
const assert = require("node:assert");
const { boot, item } = require("./harness.js");

const kinds = (log) => log.map((e) => e[0]);
const flush = async (n = 20) => { for (let i = 0; i < n; i += 1) await new Promise((r) => setImmediate(r)); };

test("pauses the download before any cookie lookup or native message", async () => {
  const b = boot({ granted: ["cookies"] });
  await b.create(item());
  const k = kinds(b.log);
  assert.ok(k.includes("pause"), "the download was never paused");
  assert.ok(k.indexOf("pause") < k.indexOf("cookies.getAll"), k.join(" > "));
  assert.ok(k.indexOf("pause") < k.indexOf("native"), k.join(" > "));
});

test("cancels and erases only after the host says ok and the item is still in_progress", async () => {
  const b = boot();
  const it = item();
  await b.create(it);
  const k = kinds(b.log);
  assert.deepStrictEqual(
    k.filter((x) => ["pause", "native", "search", "cancel", "erase"].includes(x)),
    ["pause", "native", "search", "cancel", "erase"]
  );
  assert.ok(!k.includes("resume"));
});

test("never erases an item that completed while the host was answering", async () => {
  let it;
  const b = boot({ host: async () => { it.state = "complete"; return { ok: true, version: 2 }; } });
  it = item();
  await b.create(it);
  const k = kinds(b.log);
  assert.ok(!k.includes("erase"), k.join(" > "));
  assert.ok(!k.includes("cancel"), k.join(" > "));
});

test("resumes the download when the host answers ok:false", async () => {
  const b = boot({ host: async () => ({ ok: false, reason: "captureDisabled", version: 2 }) });
  const it = item();
  await b.create(it);
  const k = kinds(b.log);
  assert.ok(k.includes("resume"));
  assert.ok(!k.includes("cancel") && !k.includes("erase"));
  assert.strictEqual(it.paused, false);
  assert.ok(b.log.some((e) => e[0] === "badge" && e[1] === "!"));
});

test("resumes the download when the host is missing (sendNativeMessage rejects)", async () => {
  const b = boot({ host: async () => { throw new Error("Specified native messaging host not found."); } });
  const it = item();
  await b.create(it);
  assert.ok(kinds(b.log).includes("resume"));
  assert.ok(!kinds(b.log).includes("cancel"));
  assert.strictEqual(it.paused, false);
  assert.ok(b.log.some((e) => e[0] === "badge" && e[1] === "!"));
});

test("resumes after 5 s when the host never answers", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const b = boot({ host: () => new Promise(() => {}) });
  const it = item();
  const done = b.create(it);
  await flush();
  assert.ok(kinds(b.log).includes("native"));
  t.mock.timers.tick(4999);
  await flush();
  assert.ok(!kinds(b.log).includes("resume"), "resumed before the 5 s timeout");
  t.mock.timers.tick(1);
  await flush();
  await done;
  assert.ok(kinds(b.log).includes("resume"));
  assert.ok(!kinds(b.log).includes("cancel"));
});

test("sends no filename when Chrome has none", async () => {
  const sent = [];
  const b = boot({ host: async (p) => { sent.push(p); return { ok: true }; } });
  await b.create(item({ finalUrl: "https://cdn.example.com/download", filename: "" }));
  assert.strictEqual(sent.length, 1);
  assert.ok(!("filename" in sent[0]) || sent[0].filename === undefined, JSON.stringify(sent[0]));

  await b.create(item({ finalUrl: "https://cdn.example.com/other", filename: "/Users/me/Downloads/report.pdf" }));
  assert.strictEqual(sent[1].filename, "report.pdf");
});

test("sends originalURL alongside url", async () => {
  const sent = [];
  const b = boot({ host: async (p) => { sent.push(p); return { ok: true }; } });
  await b.create(item({ url: "https://site.example.com/get?id=7", finalUrl: "https://cdn.example.com/f/7.zip" }));
  assert.strictEqual(sent[0].url, "https://cdn.example.com/f/7.zip");
  assert.strictEqual(sent[0].originalURL, "https://site.example.com/get?id=7");
  assert.strictEqual(sent[0].kind, "file");
});

test("does not ask for cookies unless the permission is granted", async () => {
  const sent = [];
  const b = boot({ host: async (p) => { sent.push(p); return { ok: true }; } });
  await b.create(item());
  assert.ok(!kinds(b.log).includes("cookies.getAll"));
  assert.strictEqual(sent[0].cookie, undefined);

  const g = boot({ granted: ["cookies"], host: async (p) => { sent.push(p); return { ok: true }; } });
  await g.create(item());
  assert.ok(kinds(g.log).includes("cookies.getAll"));
  assert.strictEqual(sent[1].cookie, "sid=s3cr3t");
});

test("a burst of 40 downloads hands off 25 and leaves enabled true", async () => {
  const b = boot();
  await Promise.all(
    Array.from({ length: 40 }, (_, i) => b.create(item({ finalUrl: `https://cdn.example.com/batch/${i}.zip` })))
  );
  assert.strictEqual(b.log.filter((e) => e[0] === "native").length, 25);
  assert.notStrictEqual(b.local.enabled, false);
  // The skipped 15 were never touched: they stay in the browser.
  assert.strictEqual(b.log.filter((e) => e[0] === "pause").length, 25);
});

test("dedupe and burst state survive a worker restart", async () => {
  const session = {};
  const first = boot({ session });
  await first.create(item({ finalUrl: "https://cdn.example.com/same.zip" }));
  assert.strictEqual(first.log.filter((e) => e[0] === "native").length, 1);

  const second = boot({ session });
  await second.create(item({ finalUrl: "https://cdn.example.com/same.zip" }));
  assert.strictEqual(second.log.filter((e) => e[0] === "native").length, 0, "duplicate handed off again after restart");

  for (let i = 0; i < 24; i += 1) await second.create(item({ finalUrl: `https://cdn.example.com/n/${i}.zip` }));
  const third = boot({ session });
  await third.create(item({ finalUrl: "https://cdn.example.com/over-the-limit.zip" }));
  assert.strictEqual(third.log.filter((e) => e[0] === "native").length, 0, "burst count lost on restart");
});

test("cold start sends no native message", async () => {
  const b = boot();
  await flush();
  assert.ok(!kinds(b.log).includes("native"));
});

test("registers no tabs, contextMenus or notifications listeners in the Chromium flavour", async () => {
  const b = boot({ flavour: "chromium" });
  await flush();
  const bad = b.registered.filter((n) => /^(tabs|contextMenus|notifications)\./.test(n));
  assert.deepStrictEqual(bad, []);
  assert.ok(b.registered.includes("downloads.onCreated"));
});

test("macget-health pings the host; nothing else does", async () => {
  const b = boot();
  const health = await b.message({ type: "macget-health", force: true });
  assert.deepStrictEqual(b.log.filter((e) => e[0] === "native").map((e) => e[1]), ["ping"]);
  assert.strictEqual(health.state, "connected");

  b.log.length = 0;
  await b.message({ type: "macget-capture-url", url: "https://www.example.com/watch?v=abc" });
  await b.message({ type: "macget-gesture" });
  await flush();
  assert.ok(!kinds(b.log).includes("native"));
});

test("leaves non-file downloads alone: images and small files stay in the browser", async () => {
  const b = boot();
  const image = item({ finalUrl: "https://site.example.com/photo.jpg", mime: "image/jpeg", totalBytes: 4 * 1024 * 1024 });
  const small = item({ finalUrl: "https://site.example.com/notes.zip", totalBytes: 12000 });
  const page = item({ finalUrl: "https://site.example.com/article", mime: "text/html", totalBytes: -1 });
  await b.create(image);
  await b.create(small);
  await b.create(page);
  assert.deepStrictEqual(b.log.filter((e) => ["pause", "native", "cancel", "erase"].includes(e[0])), []);
});

test("does nothing while capture is off in the extension", async () => {
  const b = boot({ local: { enabled: false } });
  await b.create(item());
  assert.deepStrictEqual(b.log.filter((e) => ["pause", "native"].includes(e[0])), []);
});

test("the Firefox flavour still loads the media module and its menus", async () => {
  const b = boot({ flavour: "firefox" });
  for (const fn of b.listeners["runtime.onInstalled"] || []) fn({ reason: "install" });
  await flush();
  const menus = b.log.filter((e) => e[0] === "menu").map((e) => e[1]);
  assert.ok(menus.includes("macget-media"), JSON.stringify(menus));
  assert.ok(!menus.includes("macget-link") && !menus.includes("macget-image"), JSON.stringify(menus));
  await b.create(item());
  assert.ok(kinds(b.log).includes("erase"));
});
