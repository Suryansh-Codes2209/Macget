# Chrome Web Store listing — MacGet Download Capture

> Last updated: 2026-12-05. Draft for version 1.5 of the existing item
> `ldmhmgglgemkoogpokfcgplbpfokcejl`. Update the same item; never rename it or
> create a new listing.

**Do not upload until the appeal on the removed item resolves** (see README.md,
"Chrome and Firefox are not the same extension"). Republishing a removed item is
itself a policy violation.

This file is not part of the package. `build.sh` zips only `build/chromium/`.

## Store listing

**Extension name** (matches `manifest.json`)

MacGet Download Capture

**Short description** (manifest `description`, 107 of 132 characters)

Hands file downloads you start in Chrome to the MacGet download manager for macOS. Requires the MacGet app.

**Detailed description** (plain text; the store strips Markdown)

```
MacGet Download Capture hands the file downloads you start in Chrome to MacGet, a download manager for macOS, so large files download faster over several connections and can be paused and resumed.

What it does
When you start a download of a real file, such as an installer, disk image, archive or document, the extension offers it to the MacGet app on your Mac. Once MacGet accepts it, Chrome's copy is removed from the download list and MacGet carries on. If MacGet is not running, is switched off, or does not accept the file within a few seconds, the download simply continues in Chrome. Nothing is lost.

Web pages, images and small files always stay in Chrome. You choose the size limit (1 MB by default) and can list sites that should never be handed over.

Signed-in downloads
Some sites only serve a file to signed-in users. Turn on "Send cookies so signed-in downloads work" in the extension's options to let MacGet download those. Chrome asks for your permission first, and you can turn it off at any time.

How to use it
1. Install MacGet for macOS from https://macget.suryansh.work.
2. In MacGet, open Settings, then Browser integration, and turn on browser capture.
3. Install this extension and start a download as usual.
The toolbar button shows whether MacGet is connected and lists recent handoffs.

Privacy
The extension talks only to the MacGet app on your own Mac. The download address, the page it came from and, if you allowed it, the cookies for that download are sent to that app and nowhere else. Nothing is sent to any server, and there are no analytics.

Requires macOS and the MacGet app. MacGet is free and open source.
```

**Category**: Productivity

**Single purpose**

Transfer browser-initiated file downloads to a locally installed download manager.

**Primary language**: English

## Graphics and assets

| Asset | Size | Status | Notes |
|---|---|---|---|
| Store icon | 128×128 PNG | Needs update | Use `shared/icons/icon-128.png` from the brand branch once it lands. |
| Screenshot 1 | 1280×800 | Needs update | Popup over a Chrome window, connected, with recent handoffs. |
| Screenshot 2 | 1280×800 | Needs update | Options page: size limit, cookie toggle, never-capture sites. |
| Screenshot 3 | 1280×800 | Needs update | A large file handed off and running in the MacGet app. |

Screenshots must not show any page-scraping or media feature; the Chrome build
has none.

## Permission justifications

| Permission | Type | Justification |
|---|---|---|
| `downloads` | permissions | Detects when you start a file download, pauses it while MacGet decides whether to take it, then either removes Chrome's copy (MacGet accepted it) or resumes it (MacGet declined or is not running). |
| `nativeMessaging` | permissions | Sends the download's address and referrer to the MacGet app installed on the same Mac, and receives its answer. This is the only way the extension communicates with anything. |
| `storage` | permissions | Saves your settings (on/off, size limit, sites never to capture), the list of recent handoffs shown in the toolbar popup, and short-lived state that prevents the same download from being handed over twice. |
| `cookies` | optional_permissions | Requested only when you turn on "Send cookies so signed-in downloads work". Reads the cookies for the address of a download you started, so MacGet can fetch files from sites you are signed in to. Never requested at install. |
| `<all_urls>` | optional_host_permissions | Requested together with `cookies` and for the same reason: Chrome only returns a site's cookies when the extension has access to that site, and a download can come from any site. The extension never reads or changes page content. |

The manifest requests no content scripts, no tab access, no context menus and no
notifications. Incognito is `not_allowed`.

## Privacy and data use

**Privacy statement**: URL, referrer and, if granted, cookies go only to the local app.

**Data use disclosure form**: the extension does not collect user data in the
store's sense. Nothing leaves the user's device: the download address, referrer,
browser user agent and (only with the optional permission) cookies are passed to
the MacGet app on the same Mac over native messaging. MacGet keeps cookies in
memory for the transfer and does not write them to disk.

| Data type | Collected (leaves the device)? | Notes |
|---|---|---|
| Authentication info | No | Cookies for a download, only with the optional permission, only to the local app. |
| Web history | No | Download addresses go only to the local app; the extension keeps the last 20 for its popup, on the device. |
| Website content | No | The extension never reads pages. |
| Everything else | No | |

Certifications: data is not sold to third parties; not used for purposes
unrelated to the single purpose; not used for creditworthiness or lending.

**Privacy policy URL**: to be filled in (the policy must state the privacy line above).

## Reviewer notes (for the 1.5 submission)

- Version 1.5 is downloads-only. Compared with 1.4 it removes the context menus,
  the "Send this URL" popup action, the content script, and the `tabs`,
  `contextMenus` and `notifications` permissions. Cookie and host access are now
  optional and off until the user turns them on.
- A download is handed over only when the MacGet app accepts it. The app treats
  every capture from this extension as a plain file download and refuses any
  other kind.
- Testing needs the MacGet app (macOS). Without it, every download continues in
  Chrome and the toolbar shows "Not connected".

## Version history

| Version | Date | Summary |
|---|---|---|
| 1.5 | draft | Downloads-only. Hands off only real file downloads (no pages, images or small files); pauses first and cancels Chrome's copy only after the app accepts; cookies opt-in; removes context menus, the popup's send action, the content script and the tabs, contextMenus and notifications permissions; incognito not allowed. |
| 1.4 | 2026-10-12 | Released with the app's 1.4.0; later removed from the store, under appeal. |
