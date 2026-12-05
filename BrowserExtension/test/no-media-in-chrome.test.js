// The guarantee this whole restructure exists to provide: the Chrome package
// contains no media-extraction code.
//
// The Chrome Web Store rejected v1.2 under the Prohibited Products policy for
// facilitating downloads of copyrighted media from YouTube. The remedy was to
// move every media path into media/, which is packaged for Firefox only. This
// test is what stops that from silently regressing — a stray `cp` in build.sh,
// or a well-meaning refactor that moves a helper back into shared/, fails here
// rather than in a review three weeks later.
//
// Runs against the ASSEMBLED output, not the sources, because the assembled
// output is what gets uploaded.

"use strict";

const test = require("node:test");
const assert = require("node:assert");
const fs = require("node:fs");
const path = require("node:path");

const BUILD_DIR = path.join(__dirname, "..", "build", "chromium");

// Patterns are deliberately specific. A bare /media/ would match the `@media`
// CSS queries in theme.css and the options page, and a guard that cries wolf
// gets disabled — which would be worse than not having one.
const FORBIDDEN = [
  { re: /\.m3u8/i, what: "HLS manifest extension" },
  { re: /\.mpd\b/i, what: "DASH manifest extension" },
  { re: /manifestURLs/, what: "sniffed-manifest payload field" },
  { re: /yt-dlp/i, what: "external media extractor" },
  { re: /extractor/i, what: "external media extractor" },
  { re: /\bwebRequest\b/, what: "webRequest permission or listener" },
  { re: /macget-media/, what: "media capture message/menu id" },
  { re: /macget-video-prefs/, what: "video overlay prefs message" },
  { re: /macget-page/, what: "send-page-video menu id" },
  { re: /sendVideo/, what: "popup Send video action" },
  { re: /showVideoButton/, what: "video overlay setting" },
  { re: /videoButtonCorner/, what: "video overlay setting" },
  { re: /videoButtonHiddenHosts/, what: "video overlay setting" },
  { re: /["']media["']/, what: 'a "media" capture kind' },
];

const TEXT_EXT = new Set([".js", ".json", ".html", ".css", ".txt", ".md"]);

function walk(dir) {
  const out = [];
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) out.push(...walk(full));
    else if (TEXT_EXT.has(path.extname(entry.name))) out.push(full);
  }
  return out;
}

test("the assembled Chrome package exists", () => {
  assert.ok(
    fs.existsSync(BUILD_DIR),
    `${BUILD_DIR} not found — run ./build.sh, which assembles it before running this test`
  );
});

test("the Chrome package contains no media-extraction code", () => {
  const files = walk(BUILD_DIR);
  assert.ok(files.length > 0, "no text files found in the Chrome package");

  const hits = [];
  for (const file of files) {
    const lines = fs.readFileSync(file, "utf8").split("\n");
    lines.forEach((line, i) => {
      for (const { re, what } of FORBIDDEN) {
        if (re.test(line)) {
          hits.push(`${path.relative(BUILD_DIR, file)}:${i + 1} — ${what}: ${line.trim()}`);
        }
      }
    });
  }

  assert.deepStrictEqual(
    hits,
    [],
    `media code reached the Chrome package:\n  ${hits.join("\n  ")}\n\n` +
      "This package cannot be uploaded to the Chrome Web Store. Move the offending " +
      "code into media/, which is packaged for Firefox only."
  );
});

test("the Chrome manifest does not request webRequest", () => {
  const manifest = JSON.parse(
    fs.readFileSync(path.join(BUILD_DIR, "manifest.json"), "utf8")
  );
  assert.ok(
    !(manifest.permissions || []).includes("webRequest"),
    "webRequest is what made stream sniffing possible; it must stay out of the Chrome build"
  );
});

const readManifest = () =>
  JSON.parse(fs.readFileSync(path.join(BUILD_DIR, "manifest.json"), "utf8"));
const readBuilt = (name) => fs.readFileSync(path.join(BUILD_DIR, name), "utf8");

test("the Chrome manifest requests exactly downloads, nativeMessaging, storage", () => {
  assert.deepStrictEqual(
    [...(readManifest().permissions || [])].sort(),
    ["downloads", "nativeMessaging", "storage"]
  );
});

test("cookies and <all_urls> are optional in Chrome", () => {
  const m = readManifest();
  assert.deepStrictEqual(m.optional_permissions, ["cookies"]);
  assert.deepStrictEqual(m.optional_host_permissions, ["<all_urls>"]);
  assert.strictEqual(m.host_permissions, undefined, "host access must not be requested at install");
});

test("the Chrome manifest has no content_scripts, tabs, contextMenus or notifications", () => {
  const m = readManifest();
  assert.strictEqual(m.content_scripts, undefined);
  const all = [...(m.permissions || []), ...(m.optional_permissions || [])];
  for (const p of ["tabs", "activeTab", "contextMenus", "notifications", "webRequest"]) {
    assert.ok(!all.includes(p), `${p} must not be requested`);
  }
});

test("the Chrome manifest is version 1.5 and incognito not_allowed", () => {
  const m = readManifest();
  assert.strictEqual(m.version, "1.5");
  assert.strictEqual(m.incognito, "not_allowed");
});

test("the Chrome package has no media wording", () => {
  const WORDING = /video|movie|stream|youtube|yt-|proxy/i;
  const hits = [];
  for (const file of walk(BUILD_DIR)) {
    const lines = fs.readFileSync(file, "utf8").split("\n");
    lines.forEach((line, i) => {
      const cleaned = line.replace(/@media\b/g, "");
      if (WORDING.test(cleaned)) hits.push(`${path.relative(BUILD_DIR, file)}:${i + 1}: ${line.trim()}`);
    });
  }
  assert.deepStrictEqual(hits, [], `reword these lines:\n  ${hits.join("\n  ")}`);
});

test("content.js is not in the Chrome package", () => {
  assert.ok(!fs.existsSync(path.join(BUILD_DIR, "content.js")));
});

test("the Chrome popup has no send-this-URL action", () => {
  for (const name of ["popup.html", "popup.js"]) {
    const text = readBuilt(name);
    for (const word of ["sendUrl", "runAction", "macget-capture-url", "tabs.query", "actionNote"]) {
      assert.ok(!text.includes(word), `${name} still contains ${word}`);
    }
  }
});

test("the Chrome options page is downloads-only", () => {
  const html = readBuilt("options.html");
  const js = readBuilt("options.js");
  for (const word of ["jumplink", "gestureWindow", "id=\"notifications\""]) {
    assert.ok(!html.includes(word) && !js.includes(word), `options still contains ${word}`);
  }
  assert.ok(html.includes('id="cookies"'), "options needs the cookies toggle");
  assert.ok(html.includes("Send cookies so signed-in downloads work"));
  assert.match(js, /permissions\.request\(/);
  assert.match(js, /permissions\.remove\(/);
  assert.match(js, /permissions\.contains\(/);
  assert.match(js, /minSizeBytes:\s*1024 \* 1024/, "minSizeBytes defaults to 1 MB");
});
