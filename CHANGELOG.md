# Changelog

All notable changes to Macget. Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions follow [SemVer](https://semver.org/).

## [Unreleased]

### Changed
- **New installs use up to 16 connections per download instead of 8.** Many servers limit the speed of each connection, so this can be much faster. MacGet still starts with 2 and backs off when a server refuses. If you already use MacGet, your number stays as it is: change it in Settings › Downloads.
- **New download engine.** Downloads from websites now run on a new engine written in Rust. Your queue, settings and unfinished downloads carry over. Servers and proxies that only accept NTLM sign-in are no longer supported; MacGet says so when it meets one.
- **Automatic proxies are followed exactly.** If your network uses an automatic proxy setup and its proxy is down, MacGet no longer connects around it. If the setup itself can't be loaded, such as a work network's at home, MacGet still connects directly.
- **Proxies that need a password.** MacGet now asks for your proxy's user name and password when the proxy wants them, and can remember them in the Keychain. A proxy is never sent a website's password.

- **Torrents are built in.** MacGet has its own torrent engine now, so there is nothing to install any more, and torrents already in your queue carry on. You can change which files to download without restarting a torrent. "Also combine connections for torrents" is gone: torrents use your main connection.
- **A torrent never replaces a file you already have.** If a file with the same name is in the folder, MacGet stops and tells you.

- **Video downloads keep working when sites change.** MacGet now gets newer versions of yt-dlp, the tool that finds the videos, from its official page, at most once a day and only if you download videos. If a video fails and there is a newer version, MacGet tries again with it. You can turn this off in Settings.
- **Videos download on MacGet's own engine.** Most videos now pause and carry on where they stopped, also after a restart, and follow your speed limit and combined connections. Live videos and sites that send video in small pieces still work as before.

### Fixed
- **Downloads to other drives are no longer refused as "Not enough disk space"** when there is plenty. macOS can report 0 bytes free for a drive other than the startup disk; MacGet now checks again another way.
- **MacGet no longer hangs when you quit** after using torrents with a router that ignores requests to open a port.
- **A video could stay on "Downloading" forever** although it had finished.
- **Your download list is saved even after the disk was full.** MacGet now tries again until it works, instead of waiting for the next change.
- **Pausing a video no longer shows it as failed.**
- **Servers that limit how often MacGet may ask.** A few refusals could leave a download on a single connection until the end. MacGet now keeps the connections it has, waits as long as the server says, and then tries for more.
- **Adding the same file twice is safe.** Both downloads used one hidden file, so removing one of them destroyed the other.
- **Private torrents reach their other trackers** when the first one is down.
- **Seeding limits work as described.** Setting the time limit to 0 now skips that limit instead of ending the seeding at once.
- **YouTube downloads work again.** YouTube refuses the version of yt-dlp that came with MacGet 1.7.0. MacGet now includes a current one.
- **A crash no longer loses your progress.** MacGet now saves how far each download has got every few seconds. Before, a crash, force-quit or power cut meant starting the download again from where it last started or was paused.
- **Downloads no longer get stuck on servers that limit connections.** After a server refused a connection, MacGet could keep retrying on that same refused connection and never get through, even once the server had room.

## [1.7.0] — 2026-12-22

Updates now come from MacGet's own website.

### Changed
- **Update checks moved to macget.suryansh.work.** MacGet now looks for new versions at `https://macget.suryansh.work/appcast.xml` instead of a GitHub Pages address. Nothing changes for you: updates are signed the same way and arrive as before. This keeps updates working if the project's GitHub home moves later.

## [1.6.0] — 2026-12-18

A friendlier window. MacGet keeps every download feature but explains itself in plain words: a sidebar, big readable numbers, and problems that tell you what happened and what to do next.

### Added
- **Sidebar window.** Downloads, Finished, Needs a look and Free books, each with a count. The toolbar holds the add-a-link field (⌘L), a Wi-Fi + iPhone connections button and Pause all.
- **Needs a look.** Downloads that are waiting, refused by the server, limited by the website or slow to find torrent peers gather in one place. Each says what happened, what MacGet is already doing and what you can do, with one clear button.
- **Big, plain figures** for the download in front: "62% downloaded · 41.6 MB/s · About 1 min left". Piece-by-piece detail and the 16 connections now sit behind a Details disclosure.
- **A calmer first screen.** "Paste or drop a link to start", a one-click download for a link you just copied, and Browse free books.

### Changed
- **New paper and ink look** with one blue accent, in Day and Night, using the system font.
- **Refined app icon.** The same arrow and three streams, on an ink ground that stays visible on dark desktops and in the Dock, plus a sharper version for small sizes.
- **Settings is bigger** (720×660 and resizable); the Network and Torrents tabs are no longer cut off.
- **The add-a-link shortcut is now ⌘L** (was ⌘K).

## [1.5.0] — 2026-12-05

A new look, and downloads that finish. MacGet moves to the Moon haze palette and a single-window Stage & Shelf layout, large downloads no longer end up Failed after a network blip, and the browser extension captures only real file downloads.

### Added
- **Stage & Shelf main window.** No sidebar: running downloads sit on the Stage (a large hero card with live piece ticks and the Wi-Fi/iPhone split, plus compact cards you can promote), queued ones in an Up next deck you drag to reorder, and finished ones in a Library grouped by the day they finished. Opens at 1180×760.
- **⌘K command bar.** Paste a link or magnet and MacGet shows its type, size and whether it can resume before you add it; or type to search the Library.
- **Library lenses that combine.** Pick Video and Archives together; lenses filter only finished downloads, so a running download is never hidden.
- **Moon haze theme.** A new palette for the app, icon, wordmark, browser extension and website, with Day and Night variants that pass WCAG AA (the old light mode did not), plus an Appearance setting.
- **Torrent port mapping.** MacGet now actually opens the listen port on your router via NAT-PMP, so other peers can reach you; torrent cards say when the port is closed.
- **Bond torrents** setting (off by default), separate from connection bonding for normal downloads.

### Fixed
- **Large downloads no longer end up Failed when every byte arrived.** A single DNS or TLS blip on one piece used to fail the whole download (Resume then "finished" it instantly). Transient errors now always retry; a piece's retry count resets whenever it makes progress; a stalled download waits and retries on its own (30 s, 1 min, 2 min, then every 5 min) instead of failing.
- **Resume never creates an all-zero "(2)" copy.** If the finished file is already in place, Resume adopts it; if the partial file is missing, the download starts over instead of claiming bytes it no longer has.
- **A download no longer fails with "Unexpected HTTP status 0"** when all its connections drop at once, for example on a flaky phone link. It reconnects instead.
- **Several downloads at once:** queue updates made within half a second of each other are no longer lost; rows left on "Downloading" after a crash or force-quit restart on launch; paused, failed and finished torrents no longer hold a download slot; Pause All no longer starts queued downloads mid-way.
- **Servers without Range support** retry from the start instead of failing on the first blip, and a server that ignores Range no longer leaves the row stuck in Queued.
- **Resume's disk-space check** counts only the bytes still to download.
- **Out-of-range thread settings in `settings.json` are clamped on load.** The default connection count and max concurrent downloads now stay within 1–16 when decoded, matching what the Settings UI allows. Thanks to @Beehtrix, MacGet's first outside contributor.

### Changed
- **Torrents are faster to find peers:** DHT bootstraps from a known router and keeps its table between launches, the bundled tracker list grows to 21, tracker timeouts are shorter, and web-seeded torrents use up to 16 connections.
- **Torrents no longer use the phone tether by default** when connection bonding is on; that is now the separate Bond torrents setting.

### Browser extension (1.5)
- **Downloads made while capture was off are no longer replayed.** The extension now hands a download over only when MacGet accepts it: the capture host waits up to 3.5 s for the app's answer, withdraws the request if none comes, and the app deletes unread anything older than two minutes. Turning capture back on ingests nothing from before.
- **Images, saved pages and small files stay in the browser.** Only real file downloads are handed over: no web pages, images or page assets, and nothing under 1 MB by default (adjustable; unknown sizes only for file types such as archives, installers and documents). This also ends Chrome's "replace?" prompt after *Save image as*.
- **No lost or duplicate downloads.** The browser's download is paused first and removed only after MacGet accepts it and while it is still running; otherwise it resumes. The app probes the URL first and refuses a web page or an unreachable server, so those stay in the browser too.
- A burst of downloads no longer turns capture off; the excess just stays in the browser. Ordinary URLs such as `/download?link=report.pdf` are no longer filtered out as redirects.
- Chrome extension is downloads-only: no context menus, no "Send this URL", no content script; permissions are `downloads`, `nativeMessaging` and `storage`, with cookies opt-in from the options page. Incognito downloads are never captured.
- Browser captures go straight to the download engine; only the Firefox add-on can start a media extraction.
- The host manifest is installed for more Chromium browsers (Arc, Vivaldi, Opera, Brave and Edge channels, Chrome Dev and for Testing), and only for browsers that are present.

## [1.4.0] — 2026-10-12

Connection bonding, a tuned BitTorrent engine, and a menu bar presence.

### Added
- **Connection bonding.** MacGet can download one file over several internet links at once — Wi-Fi plus a USB-tethered iPhone or Android phone, Ethernet, or any other interface macOS sees. Off by default; turn it on from the new **Connections** toolbar item or Settings › Network.
  - Each link must prove it reaches the internet before it joins, and drops out only after two consecutive failed probes.
  - The existing 1–16 connection budget is split across links rather than enlarged; work stealing gives the faster link more pieces.
  - A link the server rejects sits out the rest of that download without restarting it or being counted against the host.
  - Download rows and the inspector show a per-link speed breakdown and a stacked chart.
  - Applies to resumable HTTP(S) downloads. Any proxy disables it, so it can never bypass one.
  - Torrent peer connections can be spread across bonded links too (experimental).
- **Menu bar item** — a progress ring and total speed, with a menu to check or pause downloads without opening the window.
- **Torrent Performance settings** — max peers, public tracker injection (skipped for private torrents), encryption preference with an opt-in strict mode, and port mapping.
- **IPv6 DHT** when the Mac has a global IPv6 address.

### Changed
- **Faster torrents.** The peer-discovery ceiling rises from 10M to 100M (the old value stopped looking for peers at ~80 Mbps), the disk cache is larger, seeding no longer holds a download slot, and the concurrency setting is honoured.
- **Chrome extension ships without media capture.** Media extraction now lives in the Firefox build only, as required by the Chrome Web Store; download capture, cookies and referrer are unchanged.

### Fixed
- **Downloads without a `Content-Length` work.** Servers using chunked transfer no longer fail with "Server did not report file size."
- **Clicking a magnet link adds it.** MacGet launched as the `magnet:` handler but then dropped the URL.
- **The list keeps updating after the window is closed and reopened** from the Dock, instead of going silent.
- **Fast downloads no longer fail with "Chunk not found" or "Unexpected HTTP status 0".** When workers finished during the 100 ms spawn stagger, the engine could start a worker on a piece that had just been split, or treat a download that completed mid-stagger as stalled.

## [1.3.0] — 2026-07-29

Book catalogs, BitTorrent, a reworked browser extension, and an engine that backs off on evidence instead of guesswork.

### Added
- **Book catalog browsing.** A new browser (⇧⌘B) searches and browses book catalogs and sends a chosen format straight to the download queue. **Project Gutenberg** (~75k public-domain titles) and the **Internet Archive** work out of the box; any OPDS feed — including a personal Calibre server — can be added under Settings › Catalogs.
  - Downloads are named `Title - Author.epub` rather than the catalog's own `2701.epub`.
  - DRM-wrapped, priced, and loan-only editions are shown but never fetched — the detail pane explains which of the three applies.
  - Generic OPDS support covers both wire formats: 1.2 (Atom XML) and 2.0 (JSON).
  - Standard Ebooks is included but off by default: all of its OPDS feeds return 401 to anonymous clients, since access is a Patrons Circle donor benefit. Patrons can switch it on.

- **BitTorrent downloads.** Magnet links and `.torrent` files download through the queue alongside everything else, several at once, sharing the same concurrency limit, pause/resume/cancel, and quiet-hours scheduling. Add them via ⌘N, drag-and-drop, or the `magnet:` handler.
  - **Off by default.** Enabling it shows a one-time explanation: BitTorrent uploads as well as downloads, opens a listening port, and makes your IP visible to the swarm.
  - **Seeding is bounded** — ratio 1.0 or 60 minutes by default, whichever comes first, both configurable in Settings › Torrents along with an upload cap, the listening port, and DHT.
  - Rows show download *and* upload rate, and a live share ratio while seeding.
  - Internet Archive items can be fetched as a single torrent covering every file in the item — much kinder to IA than pulling files over HTTP.
  - MacGet does not search for or index torrents.

- **The browser extension talks back.** A real toolbar popup replaces the settings-form-as-popup: it shows whether MacGet is actually reachable (the native host is pinged, not a checkbox read), a recent-activity list of what was sent, and quick toggles. Plus context-menu capture on links and media, a toolbar badge, and an optional notification per capture.

- **Folder-grouped download list.** Downloads collapse into per-category folders (Video, Audio, Documents, Archives, …) that expand in place, so a long queue stays navigable.

- **Live speed chart and chunk view in the inspector.** The inspector plots throughput over time and shows per-chunk progress, so a stalled connection is visible rather than inferred.

- **Warm color theme.** New app icon and a reworked palette with named color sets for surfaces, text, and status (including a seeding state for torrents), tuned for both light and dark mode.

### Changed
- **Connections no longer ramp up — they start at full width.** The old adaptive probe opened at 4 connections and kept each new one only on a ≥15% throughput gain. But "no improvement" is the *expected* reading once the link is already saturated, so it reliably settled low precisely when the extra connections were free. A download now opens at its full effective thread count immediately, staggered 100 ms apart.
- **Backing off is now evidence-driven.** `DemotionPolicy` halves the worker count after 4 no-progress attempts in 10 s **and only while bytes are still flowing** — which separates a hostile host (refuses some connections, keeps serving the rest) from a dead local link (everything fails at once).
- **Endgame chunk splitting.** Once every outstanding piece is assigned, a freed worker splits the largest in-flight piece in half (floored at 1 MB) instead of idling, so the last slow chunk no longer sets the finish time.
- **Learned per-host caps expire after 7 days** and can be cleared from Settings › Network, which shows how many hosts currently have one. They still only ratchet downward within that window — a cap mislearned during an outage now heals itself instead of slowing that host forever.

### Fixed
- **Media downloads from authenticated pages no longer 403.** Cookies captured by the browser extension were passed to yt-dlp as `--add-header "Cookie: …"`, which yt-dlp applies to *every* request including the CDN media fetch — and YouTube rejects an authenticated `googlevideo.com` request that carries no proof-of-origin token. The probe would succeed and the download that followed would die. Cookies now go through a domain-scoped Netscape cookie jar.
- **A backgrounded extension worker no longer drops legitimate downloads.** When the MV3 service worker slept, its recent-gesture map came back empty, and a download started in a background tab matched the jump-link filter and was silently discarded. The filter now fails open.
- **Selected rows stay readable in light mode.** AppKit inverts semantic foreground colors on a selected row, but the card kept its opaque white fill — white text on white. Row text is now drawn with explicit colors that follow selection.
- `content.js` no longer installs a permanent 800 ms repositioning timer on every page visited, and the in-page capture button survives fullscreen and hostile page CSS.

### Notes
- Torrents use aria2 as the engine. It is **not** bundled: unlike the static `ffmpeg`/`yt-dlp` builds, aria2 links against five system libraries, so MacGet installs it via Homebrew on first use instead (which also means MacGet never redistributes GPL software).
- Project Gutenberg is read through Gutendex rather than Gutenberg's own OPDS feed, whose search results are one sub-feed per book rather than direct download links.
- The Internet Archive is read through its JSON search/metadata APIs because IA retired its OPDS BookServer — `bookserver.archive.org` no longer resolves.

## [1.2.0] — 2026-06-26

Media downloads, authenticated transfers, smarter organization, and live auto-updates.

### Added
- **Media (video/audio) downloads via yt-dlp.** A conservative host-based `MediaURLClassifier` routes known video/audio sites to the bundled yt-dlp + ffmpeg extractor; ordinary links still download as plain HTTP files. A format picker lets you choose quality/container.
- **Authenticated downloads.** Keychain-backed `CredentialStore` answers Basic/Digest/NTLM challenges; an auth prompt sheet captures username/password and persists it per host so authenticated downloads keep working across launches.
- **Auto-sort into category folders.** Optional `CategoryFolder` sorting drops finished files into per-type subfolders (Video, Audio, Image, Archive, …), matching the icon shown in the list.
- **Priority-aware scheduler.** A stable `DownloadScheduler` runs higher-priority downloads first while preserving insertion order on ties.
- **Sparkle auto-updates — now enabled.** The Sparkle SPM dependency is linked, Hardened Runtime is on, and `SUPublicEDKey` is set, so release builds verify (EdDSA) and install updates from the appcast. **Check for Updates…** is live in the menu bar.

### Fixed
- `FileTypeIcon` now classifies common video/audio extensions (e.g. `.mkv`, `.webm`) explicitly, so categorization is deterministic on a clean machine instead of depending on which media apps have registered the type.

## [1.1.0] — 2026-06-22

Engine throughput, reliability, correctness, and user-control improvements.

### Added
- **Adaptive concurrency (speed-aware up-scaling).** Downloads start at 4 connections and probe upward one at a time, keeping each added connection only when aggregate throughput improves ≥ 15%. Demotion (anti-leech) and the learned per-host cap always win, so probing never fights them.
- **Work-stealing chunking.** `ChunkPlanner` slices range-capable downloads into smaller pieces than workers (8 MB target, ≤ 64 pieces); finished workers immediately steal the next outstanding piece, eliminating the "one slow chunk holds up the download" long tail.
- **HTTP/3 (QUIC)** opted into per-request via `URLRequest.assumesHTTP3Capable` (falls back to HTTP/2 → HTTP/1.1).
- **Checksum verification.** SHA-256 / MD5 verified at finalize before the partial is promoted; sourced from a `#sha256=…` / `#md5=…` URL fragment or the Add sheet. Mismatch fails the download and keeps the partial.
- **`Retry-After` + jittered backoff.** 429/503 honor the server's `Retry-After` (delta-seconds or HTTP-date); other retries use capped full-jitter exponential backoff to avoid synchronized retry storms.
- **Auto-resume on network loss.** `NWPathMonitor` pauses active downloads ("Waiting for network…") and auto-resumes when connectivity returns, instead of burning retries through an outage.
- **If-Range changed-file fallback.** A server-side file change (validator mismatch) triggers one clean restart-from-scratch instead of a hard failure.
- **Bandwidth throttling.** Optional global download speed cap (token-bucket `RateLimiter`), configurable in Settings → Downloads.
- **Download priorities.** High / Normal / Low queue priority (context-menu), with a stable priority-aware scheduler.
- **Completion notifications**, configurable **request timeout** and **per-chunk retry count**, and **HTTP/HTTPS proxy** support — all in Settings → Network.
- **Continuous disk-space guard.** Re-checks free space mid-download and pauses cleanly if the volume fills up.
- **Smart file-type icons.** The list shows video / audio / image / archive / PDF / doc / code / app / disk icons (tinted by type) with a corner status badge.
- **RFC 5987 filenames** (`filename*=UTF-8''…`) and 255-byte NFC-safe filename truncation.
- **Copy Diagnostics** context action — per-chunk attempts/errors and live concurrency state.

### Changed
- Per-chunk retry count and hard cap are now driven by the configurable retry setting (was hardcoded 5 / 25).
- The engine owns its `URLSession` and rebuilds it when the proxy / timeout settings change.

### Tests
- New suites: `RetryBackoff`, `ChecksumVerifier`, `AdaptiveConcurrency` + `ChunkPlannerPieceSizing`, `RateLimiter`, `DownloadScheduler`, `FileTypeIcon`; extended `RangeProbe` (RFC 5987) and `FilenameResolver` (truncation).

[1.1.0]: https://github.com/Suryansh-Codes2209/Macget/releases/tag/v1.1.0

## [1.0.0] — Unreleased

First public release.

### Added
- **Multi-threaded download engine.** Actor-based: `DownloadEngine` schedules per `maxConcurrentDownloads`; `DownloadCoordinator` owns one download's lifecycle (probe → plan → spawn → finalize); `ChunkWorker` performs one HTTP-Range request per attempt; `FileWriter` actor serializes positional writes into a sparse partial file.
- **Adaptive parallelism.** When ≥ 4 chunk attempts in a 10-second window land with < 16 KB of progress, the engine halves its effective worker count, cancels the lowest-progress chunks, and continues. Repeats until stable.
- **Per-host parallelism memory** (`HostCapStore`). Learned caps persist to `~/Library/Application Support/Macget/host_caps.json` and ratchet downward only.
- **Staggered worker spawn** (100 ms) so anti-abuse middleboxes see a steady stream rather than a burst of TCP SYNs from one IP.
- **App Nap defense.** `ProcessInfo.beginActivity` is held while any download is running; URLSession is configured with `networkServiceType = .responsiveData` and `shouldUseExtendedBackgroundIdleMode = true`. Per-task priority set to `URLSessionTask.highPriority`.
- **Smart retry classification.** Permanent errors (401/403/404/410/451, range refusals, malformed URLs) fail fast; transient errors (`-1005` network connection lost, `-1017` cannot parse response, `-1011` bad server response, 5xx, 408, 429) retry with exponential backoff. Hard global cap of 25 attempts per chunk.
- **Pause / resume across launches.** Queue persists to `~/Library/Application Support/Macget/queue.json`; chunks resume from `nextWriteOffset` on relaunch. `If-Range` validators (ETag / Last-Modified) protect against silent file changes.
- **Live thread adjustment** (1–16) with `ChunkSplitter` for adding workers mid-flight.
- **Range probe** with HEAD then `GET Range: bytes=0-0` fallback (some servers 405 on HEAD).
- **Filename collision handling**: appends `(2)`, `(3)`, … when the destination is taken.
- **Disk-space pre-check** (refuses if file > 95 % of free space at destination).
- **Native SwiftUI** UI with `@MainActor @Observable` view models.
- **NSServices, drag-and-drop, clipboard watch, `macget://` URL scheme** for adding downloads from anywhere.
- **Sparkle wrapper** behind `#if canImport(Sparkle)` so the app builds without the dependency until you add it.
- **46 unit tests** across `ChunkPlanner`, `ChunkSplitter`, `SpeedMeter`, `FilenameResolver`, `RetryClassification`, and `HostCapStore`.

### Configuration
- Default thread count: **8** per download.
- Maximum thread count: **16** per download (industry standard; matches aria2's hardcoded ceiling).
- Default max concurrent downloads: **3**.
- Minimum macOS: **26.4 Tahoe**.

### Known limitations
- Per-host caps only ratchet downward. If a host loosens its limits, you'll need to delete `~/Library/Application Support/Macget/host_caps.json` to rediscover. A "Forget host limits" UI action is on the roadmap.
- Bandwidth competition with other apps is fundamental TCP fairness — Macget signals high QoS but cannot override the OS / network layer.

[1.0.0]: https://github.com/Suryansh-Codes2209/Macget/releases/tag/v1.0.0
