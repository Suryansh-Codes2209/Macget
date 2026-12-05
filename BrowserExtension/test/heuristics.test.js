// Tests for the extension's pure logic. Run with:
//   node --test BrowserExtension/test/
//
// Only heuristics.js is covered here — it is deliberately the only file with no
// browser API access, so it is the only one testable outside a browser. The
// surfaces that need a real browser (native messaging, popup, content script)
// have a manual QA matrix in BrowserExtension/README.md instead.

const test = require("node:test");
const assert = require("node:assert");
const h = require("../shared/heuristics.js");

test("hostnameOf", async (t) => {
  await t.test("extracts the host", () => {
    assert.strictEqual(h.hostnameOf("https://example.com/a/b?c=d"), "example.com");
  });
  await t.test("returns empty string for garbage rather than throwing", () => {
    assert.strictEqual(h.hostnameOf("not a url"), "");
    assert.strictEqual(h.hostnameOf(undefined), "");
    assert.strictEqual(h.hostnameOf(""), "");
  });
});

test("matchesHost", async (t) => {
  await t.test("matches the host exactly", () => {
    assert.ok(h.matchesHost("bit.ly", ["bit.ly"]));
  });
  await t.test("matches subdomains", () => {
    assert.ok(h.matchesHost("go.bit.ly", ["bit.ly"]));
    assert.ok(h.matchesHost("a.b.bit.ly", ["bit.ly"]));
  });
  await t.test("does NOT match a host that merely ends with the string", () => {
    // The bug a naive endsWith() would have: evil-bit.ly is a different domain.
    assert.ok(!h.matchesHost("evil-bit.ly", ["bit.ly"]));
    assert.ok(!h.matchesHost("notexample.com", ["example.com"]));
  });
  await t.test("is case insensitive and tolerates a leading dot in the list", () => {
    assert.ok(h.matchesHost("GO.BIT.LY", ["bit.ly"]));
    assert.ok(h.matchesHost("go.bit.ly", [".bit.ly"]));
  });
  await t.test("handles empty and malformed input", () => {
    assert.ok(!h.matchesHost("", ["bit.ly"]));
    assert.ok(!h.matchesHost("bit.ly", []));
    assert.ok(!h.matchesHost("bit.ly", null));
    assert.ok(!h.matchesHost("bit.ly", ["", null]));
  });
});

test("isCapturable", async (t) => {
  await t.test("accepts http and https", () => {
    assert.ok(h.isCapturable("http://example.com/f.zip"));
    assert.ok(h.isCapturable("https://example.com/f.zip"));
    assert.ok(h.isCapturable("HTTPS://example.com/f.zip"));
  });
  await t.test("rejects schemes Macget cannot re-fetch", () => {
    assert.ok(!h.isCapturable("blob:https://example.com/uuid"));
    assert.ok(!h.isCapturable("data:text/plain;base64,AAAA"));
    assert.ok(!h.isCapturable("chrome-extension://abc/f.zip"));
    assert.ok(!h.isCapturable("file:///tmp/f.zip"));
    assert.ok(!h.isCapturable(""));
    assert.ok(!h.isCapturable(undefined));
  });
});

test("isDenied", async (t) => {
  await t.test("blocks the host and its subdomains", () => {
    assert.ok(h.isDenied("mail.google.com", ["mail.google.com"]));
    assert.ok(h.isDenied("a.intranet.example.com", ["intranet.example.com"]));
  });
  await t.test("does not over-block neighbouring domains", () => {
    assert.ok(!h.isDenied("notgoogle.com", ["google.com"]));
    assert.ok(!h.isDenied("example.com", []));
    assert.ok(!h.isDenied("example.com", undefined));
  });
});

test("filenameFromUrl", async (t) => {
  await t.test("takes the last path segment", () => {
    assert.strictEqual(h.filenameFromUrl("https://example.com/a/b/report.pdf"), "report.pdf");
  });
  await t.test("ignores the query string", () => {
    assert.strictEqual(h.filenameFromUrl("https://example.com/v.mp4?token=abc"), "v.mp4");
  });
  await t.test("percent-decodes", () => {
    assert.strictEqual(h.filenameFromUrl("https://example.com/My%20File.zip"), "My File.zip");
  });
  await t.test("returns undefined when there is no usable segment", () => {
    // undefined, not "" — an empty filename would override Macget's own resolver.
    assert.strictEqual(h.filenameFromUrl("https://example.com/"), undefined);
    assert.strictEqual(h.filenameFromUrl("https://example.com"), undefined);
    assert.strictEqual(h.filenameFromUrl("garbage"), undefined);
  });
});

test("pushHistory", async (t) => {
  await t.test("prepends newest first", () => {
    const out = h.pushHistory([{ id: 1 }], { id: 2 }, 20);
    assert.deepStrictEqual(out.map((e) => e.id), [2, 1]);
  });
  await t.test("clamps to the cap, dropping the oldest", () => {
    let list = [];
    for (let i = 0; i < 30; i += 1) list = h.pushHistory(list, { id: i }, 20);
    assert.strictEqual(list.length, 20);
    assert.strictEqual(list[0].id, 29);
    assert.strictEqual(list[19].id, 10);
  });
  await t.test("does not mutate the input array", () => {
    const original = [{ id: 1 }];
    h.pushHistory(original, { id: 2 }, 20);
    assert.strictEqual(original.length, 1);
  });
  await t.test("tolerates a missing list and a bad cap", () => {
    assert.strictEqual(h.pushHistory(undefined, { id: 1 }, 20).length, 1);
    assert.strictEqual(h.pushHistory([], { id: 1 }, 0).length, 1);
    assert.strictEqual(h.pushHistory([], { id: 1 }, undefined).length, 1);
  });
});

test("formatBytes", async (t) => {
  await t.test("scales through the units", () => {
    assert.strictEqual(h.formatBytes(512), "512 B");
    assert.strictEqual(h.formatBytes(1024), "1 KB");
    assert.strictEqual(h.formatBytes(1536), "1.5 KB");
    assert.strictEqual(h.formatBytes(5 * 1024 * 1024), "5 MB");
    assert.strictEqual(h.formatBytes(3.2 * 1024 * 1024 * 1024), "3.2 GB");
  });
  await t.test("drops the decimal at three digits", () => {
    assert.strictEqual(h.formatBytes(950 * 1024), "950 KB");
  });
  await t.test("returns empty string for unknown sizes", () => {
    assert.strictEqual(h.formatBytes(0), "");
    assert.strictEqual(h.formatBytes(-1), "");
    assert.strictEqual(h.formatBytes(undefined), "");
    assert.strictEqual(h.formatBytes(NaN), "");
  });
});

test("relativeTime", async (t) => {
  const now = 1_000_000_000_000;
  const ago = (ms) => h.relativeTime(now - ms, now);

  await t.test("reports recent times as 'just now'", () => {
    assert.strictEqual(ago(0), "just now");
    assert.strictEqual(ago(30_000), "just now");
  });
  await t.test("scales through minutes, hours, days, weeks", () => {
    assert.strictEqual(ago(60_000), "1m ago");
    assert.strictEqual(ago(45 * 60_000), "45m ago");
    assert.strictEqual(ago(3 * 3_600_000), "3h ago");
    assert.strictEqual(ago(2 * 86_400_000), "2d ago");
    assert.strictEqual(ago(20 * 86_400_000), "2w ago");
  });
  await t.test("never reports a negative future time", () => {
    assert.strictEqual(h.relativeTime(now + 5000, now), "just now");
  });
});

// ---- capture policy ----------------------------------------------------------

const MB = 1024 * 1024;
const dl = (o) => Object.assign({
  id: 1,
  url: "https://cdn.example.com/files/archive.zip",
  finalUrl: "https://cdn.example.com/files/archive.zip",
  state: "in_progress",
  mime: "application/zip",
  totalBytes: 50 * MB,
  incognito: false,
}, o);
const cfg = (o) => Object.assign({ denylist: [] }, o);

test("captureDecision", async (t) => {
  await t.test("skips a saved page (text/html)", () => {
    for (const mime of ["text/html", "TEXT/HTML; charset=utf-8", "application/xhtml+xml", "multipart/related", "message/rfc822"]) {
      const d = h.captureDecision(dl({ mime, finalUrl: "https://www.example.com/watch?v=abc", totalBytes: 5 * MB }), cfg());
      assert.strictEqual(d.capture, false, mime);
    }
  });
  await t.test("skips images, JSON, CSS and JS", () => {
    for (const mime of ["image/png", "image/svg+xml", "image/jpeg", "application/json", "text/css", "text/javascript"]) {
      const d = h.captureDecision(dl({ mime, totalBytes: 20 * MB }), cfg());
      assert.strictEqual(d.capture, false, mime);
    }
  });
  await t.test("skips a known size under 1 MB by default", () => {
    const d = h.captureDecision(dl({ totalBytes: MB - 1 }), cfg());
    assert.deepStrictEqual(d, { capture: false, reason: "small" });
  });
  await t.test("captures a known size of 1 MB or more", () => {
    assert.deepStrictEqual(h.captureDecision(dl({ totalBytes: MB }), cfg()), { capture: true, reason: "ok" });
  });
  await t.test("minSizeBytes 0 captures any known size", () => {
    const d = h.captureDecision(dl({ totalBytes: 10, finalUrl: "https://site.example/notes.txt", mime: "text/plain" }), cfg({ minSizeBytes: 0 }));
    assert.strictEqual(d.capture, true);
  });
  await t.test("unknown size is captured only for an allowlisted extension or MIME", () => {
    const unknown = { totalBytes: -1 };
    assert.strictEqual(h.captureDecision(dl({ ...unknown, finalUrl: "https://site.example/setup.dmg", mime: "" }), cfg()).capture, true);
    assert.strictEqual(h.captureDecision(dl({ ...unknown, finalUrl: "https://site.example/get?id=4", mime: "application/pdf" }), cfg()).capture, true);
    assert.strictEqual(h.captureDecision(dl({ ...unknown, finalUrl: "https://site.example/get?id=4", mime: "audio/mpeg" }), cfg()).capture, true);
    assert.deepStrictEqual(
      h.captureDecision(dl({ ...unknown, finalUrl: "https://site.example/get?id=4", mime: "text/plain" }), cfg()),
      { capture: false, reason: "unknown-size" }
    );
    assert.strictEqual(h.captureDecision(dl({ ...unknown, finalUrl: "https://site.example/data.csv", mime: "" }), cfg()).capture, false);
    // minSizeBytes 0 does not open the door to unknown sizes.
    assert.strictEqual(h.captureDecision(dl({ ...unknown, finalUrl: "https://site.example/data.csv", mime: "" }), cfg({ minSizeBytes: 0 })).capture, false);
  });
  await t.test("skips incognito, byExtensionId and non-in_progress items", () => {
    assert.strictEqual(h.captureDecision(dl({ incognito: true }), cfg()).capture, false);
    assert.strictEqual(h.captureDecision(dl({ byExtensionId: "otherext" }), cfg()).capture, false);
    assert.strictEqual(h.captureDecision(dl({ state: "complete" }), cfg()).capture, false);
    assert.strictEqual(h.captureDecision(dl({ state: "interrupted" }), cfg()).capture, false);
  });
  await t.test("skips blob:, data: and denylisted hosts", () => {
    assert.strictEqual(h.captureDecision(dl({ url: "blob:https://x/uuid", finalUrl: "blob:https://x/uuid" }), cfg()).capture, false);
    assert.strictEqual(h.captureDecision(dl({ url: "data:application/zip;base64,AA", finalUrl: "" }), cfg()).capture, false);
    assert.strictEqual(h.captureDecision(dl({}), cfg({ denylist: ["example.com"] })).capture, false);
  });
  await t.test("captures /download?link=report.pdf", () => {
    const d = h.captureDecision(dl({ finalUrl: "https://example.com/download?link=report.pdf", mime: "application/pdf", totalBytes: 5 * MB }), cfg());
    assert.deepStrictEqual(d, { capture: true, reason: "ok" });
  });
});

test("burstGate", async (t) => {
  const run = (n, start, urlOf) => {
    let state = {};
    const out = [];
    for (let i = 0; i < n; i += 1) {
      const r = h.burstGate(state, urlOf(i), start + i);
      out.push(r);
      state = r.state;
    }
    return { out, state };
  };

  await t.test("allows the first 25 in a 10 s window", () => {
    const { out } = run(25, 1_000_000, (i) => `https://s.example/${i}.zip`);
    assert.ok(out.every((r) => r.allow));
  });
  await t.test('skips the 26th and reports reason "burst"', () => {
    const { out } = run(26, 1_000_000, (i) => `https://s.example/${i}.zip`);
    assert.deepStrictEqual([out[25].allow, out[25].reason], [false, "burst"]);
  });
  await t.test("window resets after 10 s", () => {
    const { state } = run(30, 1_000_000, (i) => `https://s.example/${i}.zip`);
    const r = h.burstGate(state, "https://s.example/late.zip", 1_000_000 + 10_001);
    assert.strictEqual(r.allow, true);
  });
  await t.test("same URL within 15 s is a duplicate", () => {
    const first = h.burstGate({}, "https://s.example/a.zip", 5_000_000);
    const again = h.burstGate(first.state, "https://s.example/a.zip", 5_000_000 + 14_000);
    assert.deepStrictEqual([again.allow, again.reason], [false, "duplicate"]);
    const later = h.burstGate(first.state, "https://s.example/a.zip", 5_000_000 + 15_001);
    assert.strictEqual(later.allow, true);
  });
  await t.test("never returns a state that disables capture", () => {
    const { out, state } = run(100, 1_000_000, (i) => `https://s.example/${i}.zip`);
    assert.ok(out.every((r) => !("enabled" in r.state)));
    assert.deepStrictEqual(Object.keys(state).sort(), ["count", "recent", "windowStart"]);
  });
  await t.test("does not mutate the state it was given", () => {
    const state = { windowStart: 0, count: 0, recent: {} };
    h.burstGate(state, "https://s.example/a.zip", 1);
    assert.deepStrictEqual(state, { windowStart: 0, count: 0, recent: {} });
  });
});
