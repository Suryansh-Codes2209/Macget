# MacGet Browser Capture Extension

Hands file downloads you start in your browser to MacGet, with the referrer and
(if you allow it) the cookies needed for signed-in downloads. Works with Chrome,
Edge, Brave, Arc, Vivaldi, Opera, and Firefox.

Pages, images, page assets and small files always stay in the browser, and the
browser drops its own copy only after MacGet has accepted the download.

## Chrome and Firefox are not the same extension

The Chrome build captures **file downloads only**. It has no context menus, no
"send this page" action, no video overlay, and no path to MacGet's extractor —
that code is not merely disabled, it is not in the package. The app enforces the
same rule from its side: a capture from a Chromium extension is always a plain
file download, and a media capture is accepted only from the Firefox add-on.

The Chrome Web Store rejected v1.2 under its Prohibited Products policy for
facilitating downloads of copyrighted media from YouTube, an item-level
rejection. Firefox's add-on policies permit that class of extension, so the
Firefox build keeps it.

| | Chrome / Edge / Brave | Firefox |
|---|---|---|
| Capture file downloads (pause, offer, cancel only on accept) | ✅ | ✅ |
| Skip pages, images and small files | ✅ | ✅ |
| Cookies for signed-in downloads | opt-in (optional permission) | ✅ (required permission) |
| Link / image context menus, "Send this URL" | ❌ (removed in 1.5) | ❌ (removed in 1.5) |
| Video overlay button | ❌ | ✅ |
| Media context menus, "Send video" | ❌ | ✅ |
| HLS/DASH detection, extractor handoff | ❌ | ✅ |
| Permissions | `downloads`, `nativeMessaging`, `storage` | adds `cookies`, `webRequest`, `tabs`, `contextMenus`, `notifications`, host access |

Macget itself keeps media extraction on every platform — paste a page URL into
the app. Only the Chrome *extension* drops it.

**Do not upload a Chrome package until the appeal on case 2-7571000041635
resolves.** Republishing a removed item is itself a policy violation and
escalates to the developer account.

## How it works

```
Browser download starts (downloads.onCreated)
  → captureDecision(): real file download? (not a page, image or page asset;
    known size ≥ the size floor, or an unknown size with a file-type extension)
  → burstGate(): not a duplicate, not past 25 in 10 s
  → downloads.pause()
  → native message {kind:"file", url, originalURL, referer, cookie?, …}, 5 s timer
      host (MacgetCaptureHost) writes <uuid>.json = {v:2, sender, receivedAt,
      deadline: +3.5 s, request} into ~/Library/Application Support/Macget/incoming/
      app claims it (rename to .claimed), checks policy, probes the URL (≤ 2 s),
      writes <uuid>.ack or <uuid>.nack {reason}
      host answers ok only on .ack; at the deadline it withdraws the file
  → ok and still in progress: cancel + erase the browser's copy
    anything else: resume the browser's download, badge "!"
```

What this guarantees:

- **Nothing is lost.** The browser's copy is cancelled only after the app wrote
  an ack. A missing host, a refused capture, or no answer in 5 s resumes it.
- **Nothing is replayed.** The host withdraws a request nobody claimed, and the
  app deletes unread anything older than 120 s or written by a 1.4 host. A
  download made while MacGet was off is not ingested when capture is turned back on.
- **Nothing is duplicated.** The download is paused before the slow steps, and a
  download that already finished is never erased.

Refusal reasons the app writes: `captureDisabled` (auto-capture is off in
MacGet), `mediaNotAllowed`, `invalid`, `probeFailed`, `notAFile` (the server
answered with a web page), `late`.

## One-time setup

1. **In MacGet:** Settings → Browser integration → turn on browser capture. This
   installs the native-messaging host manifest for every supported browser that
   has been run on this Mac, and starts watching the inbox.
2. **Install the extension** (below). Keep Macget installed at a stable location —
   the host path is re-stamped each launch, so moving `Macget.app` and relaunching
   is fine, but the manifests point at wherever Macget last ran.

### Chrome / Edge / Brave (Web Store)

**Currently unavailable.** The listing at
`chromewebstore.google.com/detail/ldmhmgglgemkoogpokfcgplbpfokcejl` was removed —
see the policy note above. Install unpacked in the meantime.

### Chrome / Edge / Brave (unpacked)

1. Run `./build.sh` to assemble `build/chromium/`.
2. Go to `chrome://extensions` (or `edge://extensions`, `brave://extensions`).
3. Enable **Developer mode**.
4. **Load unpacked** → select the `build/chromium/` folder.
5. The extension ID must be `knccbiljmilfmhfellkfbdmilpbdkgni` (pinned by the
   `key` in `manifest.json`).

`NativeMessagingInstaller.chromiumExtensionIDs` lists both the old Web Store ID
and the unpacked ID; the host manifest trusts those two and nothing else. If a
new Web Store listing is ever approved, **its ID must be added there** or capture
fails silently with no user-visible error.

### Firefox (temporary add-on)

1. Run `./build.sh` to assemble `build/firefox/`.
2. Go to `about:debugging#/runtime/this-firefox`.
3. **Load Temporary Add-on** → select `build/firefox/manifest.json`.
   (Temporary add-ons are removed when Firefox restarts; for a permanent install,
   sign the `dist/macget-firefox.zip` via addons.mozilla.org.)

## Using it

**Toolbar popup** — connection state, the master capture toggle, and the last 8
captures. The connection state comes from a ping to the native host, sent only
when the popup or options page asks — never on browser start.

**Right-click menus** *(Firefox only)* — video and audio targets and “Send this
page's video to MacGet,” which hands the page URL to MacGet's extractor.

**Video button** *(Firefox only)* — hover a video player and a MacGet button
appears in the corner. It survives fullscreen and reports whether the handoff
actually worked.

**Options page** (toolbar popup → *All settings*, or the extension's Options) has
the size floor (default 1 MB), the cookie opt-in, the domain denylist, video-button
settings on Firefox, plus a
**Diagnostics** section: check the connection, see the extension ID and host name,
and read the last error verbatim. Start there when a download isn't being captured.

## Layout

```
shared/              media-free core. Ships to every browser.
  heuristics.js      pure logic: captureDecision, burstGate, host matching, formatting
  background.js      the handoff (pause, offer, cancel or resume), health, badge
  popup.html/.js     toolbar popup
  options.html/.js   settings page
  theme.css          shared tokens and controls
media/               FIREFOX ONLY. Never copied into the Chrome package.
  media.js           menus, notifications, tab teardown, HLS-DASH sniffing, captureMedia()
  content-video.js   the in-page video overlay
  media-ui.js        wires the two HTML fragments below (and the popup's tab action)
  popup-media.html   "This tab" card with "Send video", spliced into shared/popup.html
  options-media.html "Video button" settings, spliced into shared/options.html
targets/             the one file that differs per browser
  chromium/manifest.json
  firefox/manifest.json
test/                node --test: heuristics, the handoff (harness.js = fake chrome),
                     and the Chrome downloads-only guard
build/               generated. build/chromium/ and build/firefox/ are loadable.
```

`heuristics.js` is loaded three ways, which is why it defines globals rather than
using ES modules: `importScripts()` from Chrome's service worker, the
`background.scripts` array on Firefox, and `require()` from the Node tests.

`media.js` registers itself through the two extension points the core exposes
(`MACGET_MESSAGE_HANDLERS`, `MACGET_EXTRA_DEFAULTS`; the options page adds
`MACGET_OPTION_SECTIONS`) instead of the core branching on a media kind. Context
menus, notifications and tab teardown exist only for it, so they live in it too.
That is why `shared/` reads as a download-capture extension with no removed
feature — because it is one.

## Building / packaging

```sh
./build.sh                       # assembles build/, verifies, writes dist/*.zip
node --test "test/*.test.js"     # all suites; the guard needs build.sh run first
node --test test/heuristics.test.js   # pure-logic tests alone
```

Quote the glob. `node --test test/` resolves the directory as a module path and
fails with `MODULE_NOT_FOUND` rather than scanning it.

`build.sh` copies `shared/` into both targets and `media/` into Firefox only,
splices the `<!--MEDIA-SECTION-->` marker in the two HTML files, then runs
`test/no-media-in-chrome.test.js` against the assembled Chrome package and
**fails the build** on any media identifier or wording, or on any permission
beyond `downloads`, `nativeMessaging`, `storage`. The handoff tests run before
assembly. Adding a core file means
adding it to `CORE_JS` in `build.sh`, or both targets ship without it.

Note the direction of the HTML splice: it inserts into a media-free base rather
than cutting from a full one. If it ever breaks, Chrome stays clean and Firefox
loses a settings panel — the failure mode points the safe way.

## Testing

- `test/heuristics.test.js` — the capture policy (`captureDecision`), the burst
  and dedupe gate (`burstGate`), host matching, formatting.
- `test/background.test.js` — the real `background.js` against a fake `chrome`
  (`test/harness.js`): pause before anything slow, cancel only on ok while still
  in progress, resume on refusal / missing host / 5 s timeout, no filename when
  Chrome has none, cookies only when granted, gate state across a worker restart,
  no host contact on start-up.
- `test/no-media-in-chrome.test.js` — walks the assembled `build/chromium/` and
  fails on media identifiers or wording, extra permissions, content scripts, or
  the removed popup and options controls.

The app side has XCTest coverage in `MacgetTests/`: `CapturePolicyTests`,
`CaptureInboxTests`, `CaptureHostTests` (spawns the built host binary) and
`NativeMessagingInstallerTests`.

Everything else needs a real browser. Manual matrix:

| Area | Check |
|---|---|
| Popup — connected | With MacGet running and integration on, the pill reads **Active**. |
| Popup — not connected | Quit MacGet / turn integration off → pill reads **Not connected**, **Check again** is offered. A started download stays in the browser. |
| Capture off in the app | Turn auto-capture off in MacGet, download three files in Chrome, turn it back on: nothing is ingested. |
| Not a file | "Save image as" and "Save page as" stay in Chrome with no MacGet activity. |
| Handoff | A 50 MB zip pauses in Chrome, appears in MacGet, then disappears from Chrome's list. |
| Host missing | Quit MacGet and remove the host manifest: the download continues in Chrome and the badge shows "!". |
| Popup — paused | Toggle capture off → pill reads **Paused**; downloads stay in the browser. |
| Recent list | Capture something → it appears with host and relative time. A capture attempted while disconnected appears tagged **Not sent**. |
| Context menus | Chrome has none. On Firefox, a `<video>` and the page background offer the media entries. |
| Badge | ✓ flashes after a capture; ! flashes when a download stayed in the browser and persists while the host is unreachable; both vanish when the badge option is off. |
| Cookies | Options → turn on *Send cookies*: Chrome asks for permission. A signed-in download then works; turning it off removes the permission. |
| Video button (Firefox) | Hover a player → button appears in the configured corner. Go fullscreen → it is still there. With Macget quit, clicking reports **Macget not connected**. |
| Video button (Chrome) | Hover a player on any site → **no** button appears. The popup has no *Send video*, and Options has no *Video button* section. |
| Worker sleep | `chrome://serviceworker-internals` → **Stop** the worker → start a download → it is captured, and the dedupe/burst state from before the stop still applies. |
| Options | Every control persists across a reload; Diagnostics → **Check connection** reflects Macget actually running or not. |

## Notes & limits

- **Cookies** are opt-in on Chrome (Options → *Send cookies so signed-in downloads
  work*). They go only to the local app, which keeps them in memory for the
  transfer and **never writes them to disk** (`queue.json` is redacted). Some
  sites with extra anti-bot protection may still fail; those stay in the browser.
- **The app probes the URL before accepting.** A server that refuses the probe or
  answers with a web page keeps the download in the browser. The probe falls back
  to `GET Range: bytes=0-0` when HEAD fails, which can use up a one-time download
  token; the app's own download then fails after the browser's copy was cancelled.
  Known limit.
- **A cold start usually stays in the browser.** If MacGet is not running, the
  host launches it, but the app rarely answers inside the 3.5 s budget, so the
  first download stays in the browser. Intended.
- **The popup cannot show download progress.** The host answers once and exits.
  The Recent list says what was *accepted*, not how far along it is.
- **1.4 hosts and 1.5 apps.** A 1.5 app deletes 1.4-format inbox files unread. A
  1.5 extension talking to a 1.4 host gets an immediate ok without the app's
  acceptance; update the app with the extension.
- The Chromium extension ID is pinned via a public `key` in the manifest. The matching
  private key (used only to publish a `.crx`/store build) is kept out of the repo.
  `build.sh` strips the `key` from the store zip.
- Safari is not supported yet — it requires a Safari App Extension bundled and signed
  with an Apple Developer team.
