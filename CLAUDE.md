# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project

Macget is a SwiftUI/macOS multi-threaded download manager. Single Xcode project at the repo root; sources are committed Swift files (the `.xcodeproj` is also committed). No Swift Package Manager build — Xcode/`xcodebuild` only. Building also needs Rust (rustup, stable): the "Build Rust engine" phase runs `scripts/build-engine.sh`.

## Build, run, test

```bash
# Build (Debug)
xcodebuild -project Macget.xcodeproj -scheme Macget -configuration Debug build

# Run all tests
xcodebuild test -project Macget.xcodeproj -scheme Macget -destination 'platform=macOS'

# Run a single test (class or method)
xcodebuild test -project Macget.xcodeproj -scheme Macget -destination 'platform=macOS' \
    -only-testing:MacgetTests/ChunkPlannerTests
xcodebuild test -project Macget.xcodeproj -scheme Macget -destination 'platform=macOS' \
    -only-testing:MacgetTests/ChunkPlannerTests/test_evenSplit

# Release / signed / notarized DMG (one-time setup required — see scripts/release.sh header)
./scripts/release.sh

# Publish the Homebrew cask after the GitHub Release asset is uploaded
./scripts/publish-cask.sh
```

Interactive dev: open `Macget.xcodeproj` in Xcode and ⌘R / ⌘U.

### Homebrew tap

MacGet is distributed through a third-party tap, `Suryansh-Codes2209/homebrew-macget`
(checked out as a sibling of this repo at `../homebrew-macget`), not through
`homebrew/cask` — the latter requires 225 stars / 90 forks / 90 watchers for a
self-submission.

`scripts/macget.cask.tmpl` is the single source of the cask text; `release.sh`
renders it to `dist/macget.rb` and `publish-cask.sh` verifies the SHA against
GitHub's server-computed asset digest before pushing. The cask strips the quarantine
xattr in a `postflight` block because the DMG is ad-hoc signed rather than notarized
— `homebrew/cask` forbids exactly that, so an upstream submission would need
notarization first, not just more stars.

**Update feed.** From 1.7.0 the `SUFeedURL` is `https://macget.suryansh.work/appcast.xml`,
served by the private `macget-site` Worker from the GitHub Pages copy of `site/appcast.xml`
(`lib/appcast.ts` there). Older installs poll the GitHub Pages URL directly, so keep
publishing `site/` to Pages. Moving the feed off a github.io address is what makes a repo
transfer (e.g. to an organisation) safe: Pages URLs are not redirected on transfer, so
older installs need a copy kept at the old path, and the site's `APPCAST_ORIGIN` changes.

The release asset must be named exactly `macget.dmg`. The Sparkle appcast's
`<enclosure url>` points at it, so renaming published assets breaks in-app updates
for existing users. `publish-cask.sh` fails loudly if the name is wrong.

## Naming & docs caveats

- **Two casings, by design.** Every *technical identifier* — code, Xcode target/scheme, project file (`Macget.xcodeproj`), bundle ID (`com.suryansh.Macget`), os.Logger subsystem (`com.macget`), produced artifacts (`Macget.app`, `Macget-<version>.dmg`), and on-disk paths — uses lowercase **`Macget`**. The *human-facing brand* — README headings/tagline, the marketing site (private repo `Suryansh-Codes2209/macget-site`, checked out at `../macget-site`), `site/index.html`, and the SVG wordmark — is **`MacGet`** (capital G). Rule of thumb: anything a compiler, shell, or the filesystem reads is `Macget`; anything a person reads as the product name is `MacGet`. The README's Install/First-launch section intentionally keeps `Macget` because it refers to the literal app bundle and the verbatim macOS Gatekeeper dialog. (`scripts/release.sh` already uses the correct `Macget` `SCHEME`/`PROJECT` — the old "release.sh will fail" note is obsolete.)
- The app's Finder display name is currently the bundle name `Macget`. To make the launched app and Gatekeeper read `MacGet`, set `CFBundleDisplayName` = `MacGet` in `Info.plist` (not yet done — it changes the Gatekeeper string and DMG label, so weigh it before a release).
- Build setup is just "open `Macget.xcodeproj` and ⌘R" — the `.xcodeproj` is committed with all source references. `SETUP.md` is a lean contributor/release guide; the old "create a fresh project + symlink folders" workflow is gone.
- Architecture is documented in [`docs/architecture.md`](docs/architecture.md) (linked from the README) and summarized in the Architecture section below.
- Minimum macOS is **26.4 (Tahoe)** — set in both `MACOSX_DEPLOYMENT_TARGET` and `Info.plist`'s `LSMinimumSystemVersion`. Don't lower without confirming the codebase doesn't depend on Tahoe-only APIs.

## Architecture

The download engine is the heart of the app. Everything else is glue around it.

### Object graph (constructed once in `MacgetApp.init`)

`AppEnvironment` (`Macget/App/AppEnvironment.swift`) is the DI container. It owns:

- `DownloadStore` — actor; persists the queue as `~/Library/Application Support/Macget/queue.json`. It loads the file once and keeps the queue in memory; upserts mutate memory and only the file write is debounced 500ms (re-reading the file per upsert lost updates inside the window). `flushIfNeeded()` is called explicitly at app shutdown.
- `DownloadEngine` — top-level actor; owns all `Download` models and an `AsyncStream<EngineEvent>` that the UI subscribes to.
- `UpdaterController` — Sparkle wrapper, gated by `#if canImport(Sparkle)` so the app still builds before the SPM dep is added.
- `ClipboardWatcher` — `@MainActor`; polls `NSPasteboard.general` 1Hz, fires a callback when a new http(s) URL appears.
- `AppSettings` (struct) loaded/saved by `SettingsStore` (`settings.json` next to `queue.json`).

`AppDelegate.applicationShouldTerminate` returns `.terminateLater` and asynchronously calls `engine.suspendAllForShutdown()` + `store.flushIfNeeded()` before allowing the process to exit. Don't break this — partial-file state and queue state will desync if shutdown skips it.

### The download pipeline (one file)

`DownloadEngine` (actor) holds the queue and respects `AppSettings.maxConcurrentDownloads`. For each running HTTP download it spawns a job: `RustDownloadJob` by default (see Rust engine), or the Swift engine's `DownloadCoordinator` (also an actor), which owns the lifecycle as follows:

1. **Probe** — `RangeProbe.probe()` does HEAD first, falls back to `GET Range: bytes=0-0` (some servers 405 on HEAD). Records `totalBytes`, `Accept-Ranges`, `ETag`, `Last-Modified`.
2. **Disk-space check** — refuses if the bytes still needed (total minus what an on-disk partial already holds) exceed 95% of free space at the destination.
3. **Plan chunks** — `ChunkPlanner.plan()`. Threads clamped to `1...16` (`Download.maxThreadCount`) AND further clamped so each chunk is ≥ 64KB (`minimumChunkBytes`). Range-capable downloads are additionally sliced into *more pieces than workers* — an 8MB target piece size up to `maxPieces` (256) — so finished workers steal the next outstanding piece. When the server doesn't support Range, falls back to one chunk.
4. **Allocate** — `FileWriter` (actor) opens the partial file `<destFolder>/.<filename>.macget-partial` and `truncate(atOffset:)`s to the full size. APFS keeps it sparse.
5. **Stream** — a dynamic worker pool, not a task group over all chunks. The Coordinator spawns up to `effectiveThreadCount()` workers (staggered 100ms apart so a burst of SYNs doesn't trip anti-abuse middleboxes) and keeps every slot busy via `fillIdleSlots`: steal the next outstanding piece, or — once every piece is assigned — split the largest in-flight one (`SlotFiller` → `ChunkSplitter`, IDM's in-half division rule, floored at 1MB so a reconnect isn't spent on a scrap). Each chunk runs through `ChunkWorker` (one HTTP attempt, NSURLSession delegate bridging into `AsyncThrowingStream<Data>`, 64KB buffered writes), wrapped in `processChunkWithRetries` (max 5 attempts, exponential backoff). Some `ChunkError` cases (`rangeRefused`, `wrongContentRange`, `chunkNotFound`, `writerUnavailable`) are non-retryable.

   **There is no upward concurrency probe.** A download opens at its full effective count immediately. An earlier design started at 4 and added one connection per 3s, keeping it only on a ≥15% throughput gain — but "no improvement" is the *expected* reading once the link is saturated, so it reliably settled low precisely when extra connections were free. Backing off is now driven by evidence instead: `DemotionPolicy` halves the worker count after 4 no-progress attempts in 10s, **and only while bytes are still flowing**. That last condition separates a hostile host (refuses some connections, keeps serving the rest) from a dead local link (everything fails at once) — without it, a brief Wi-Fi drop wrote a `HostCapStore` entry against a blameless server.
6. **Finalize** — `FilenameResolver.uniqueURL` resolves "(2)", "(3)" suffixes if the destination collides, then `moveItem` from `.macget-partial` to the final name.

A 250ms publish loop in the Coordinator emits `DownloadSnapshot` (live progress/speed/ETA) to the engine. `SpeedMeter` (actor) is a 3-second rolling window over `(date, totalBytes)` samples; ETA returns nil below 1 KB/s.

`URLSessionFactory.shared` is a single process-wide `URLSession` with `httpMaximumConnectionsPerHost = 20`, `waitsForConnectivity = true`, `requestCachePolicy = .reloadIgnoringLocalCacheData`, and a `Macget/<version> (macOS X.Y)` UA. Use it everywhere — don't construct ad-hoc sessions.

### Rust engine (`engine/`, the default for http(s) downloads)

The HTTP engine is a Rust workspace in `engine/` (`docs/plans/2026-12-22-rust-engine-migration.md`). The app links it as a static library. The Swift engine ("The download pipeline" above) takes over when Rust hands a download back. `defaults write com.suryansh.Macget MacgetHTTPEngine swift` sends everything to Swift (read when each download starts; delete the key to go back).

- `scripts/build-engine.sh` writes `engine/target/xcode/libmacget_ffi.a`, always a release build. The library is a file in the Frameworks phase, not an `OTHER_LDFLAGS` entry, so a Rust-only change relinks the app. The app target has `ENABLE_USER_SCRIPT_SANDBOXING = NO` because cargo can't run sandboxed. Release is arm64-only.
- `Macget/Engine/Rust/`: `RustEngineBridge.swift` (`RustSession`: a spec in, an `AsyncStream<RustEvent>` out) and `RustEngineMessages.swift` (the JSON messages). The bridging header is `engine/macget-ffi/include/macget.h`.
- `EngineRouter.choose` picks the engine per run: Rust for every http(s) file. `DownloadEngine.makeJob` builds the job. An injected `URLSession` always means Swift.
- **Proxies:** `ProxyRoute` works out the route when a run starts (app setting, else the system's, running a PAC script if there is one): an ordered list, and the spec carries it. The engine takes the next entry only when one can't be reached at all, and connects directly only when the list says so. macOS's own "direct" after a script counts only when the script can't be loaded; `URLSession` also uses it when the script's proxies are down. The engine tunnels https with `CONNECT`, sends http as absolute-form, and leaves the target's DNS lookup to the proxy. Through SOCKS 5 (system setting only) everything is tunnelled; SOCKS 4 goes to Swift. A system route holds for one server only (`proxy_per_origin`), so when a redirect leads to another the engine asks (`route_needed`) and the app answers with `set_route`; no answer, or an empty one, fails as `unsupported` and goes to Swift. Never connect directly when the route is unclear.
- **Proxy passwords:** the engine signs in with Digest or Basic (HTTP, only after the proxy asked) or a user name and password (SOCKS 5). The failure names the proxy (`Failure.proxy`), the app asks with `SignIn.proxy` and stores the answer in `CredentialStore` under its own key, so a proxy and a server never get each other's password. macOS's own saved proxy passwords aren't read. A proxy that offers only NTLM goes to Swift once there is a password for it.
- **Signing in** (`auth.rs`, shared by servers and proxies): the strongest scheme offered wins, Digest (SHA-256, MD5) before Basic, and never a weaker one after a refusal. A refused password is not sent twice: it can lock an account. Workers share the nonce and its count; when it runs out (`stale=true`) the request is signed again at once, without counting as a failed attempt. An extra link gets a nonce of its own. Only NTLM and Negotiate go to Swift.
- **Combined links:** the app decides which links may be used (`RustDownloadJob.usableLinks`, sent in the spec and as `set_links` when they change; none through a proxy) and the engine splits workers over them. The default route's connections are never bound to an interface, so a VPN keeps working; extra links are pinned with `IP_BOUND_IF`. Rules match the Swift engine (see Connection bonding), with these differences: an extra link follows redirects itself, because signed URLs are often tied to the address that asked; an expired one is fetched again once; HTTP/2 workers sharing a lost connection count as one strike; and a piece the default link failed to move goes to an extra link, so a dead Wi-Fi doesn't fail a download the phone can finish. Tests give a link its own server with `net::set_test_link`.
- `RustDownloadJob` is the twin of `DownloadCoordinator`: the session moves the bytes, the job owns naming, disk checks, the `Download` record and the final move. Every end goes through the session's terminal event, so the engine has released the partial before a state is reported. Both engines use the same partial and pieces and can finish each other's downloads.
- **No Range, or no size:** one stream, and every retry or stall restart begins at byte 0 (`Ctx.start_over`; continuing at the old offset would write the file's beginning into its middle). Without a size the session's only piece ends at `OPEN_END`; events carry `total: null` and no pieces, and `RustDownloadJob` keeps one `Chunk` with `endByte` -1, as Swift does.
- **Requests are the scarce thing on some hosts** (proof.ovh.net refuses the fifth in 10 s, even on one connection). A piece's end can move while its worker runs (`Slice`, `split_off`, `absorb`); bytes are claimed under a lock before they are written, so a split never takes bytes a worker is writing. After a 429/503 drop the refused workers, not the ones that got through.
- **Failures:** `unsupported` and `internal` hand the download to a `DownloadCoordinator` with the same pieces (`makeFallback`), once per run; `RustDownloadJob` then only forwards to it. A changed file or a partial that doesn't match its records starts over once. Disk errors pause. 429/503 on the probe is retried inside the engine (`patient_probe`), and a temporary probe failure on a resume parks the download as waiting instead of failing it: Rust probes at every start, Swift doesn't on a resume. A learned connection cap goes to `HostCapStore`, except a throttle down to 1, which may be a server that was briefly too busy.
- `DownloadFiles` holds the steps around a transfer that both jobs share. Change them there, not in one job.
- `EngineRun` says which engine ran a download; it feeds the "Engine:" line of Copy diagnostics and `EngineStatsLog`, which appends one line per finished or failed HTTP download to `engine-stats.jsonl` in Application Support/Macget (capped at 1 MB, never sent anywhere). It must never hold URLs, hosts or file names. Only `AppEnvironment` passes a log, so tests don't write to the user's file.
- `RustEngineError` turns failure kinds into the wording `StatusCopy` matches on.
- The message format is pinned by `engine/macget-ffi/fixtures/`, which both the Rust and Swift tests check. Change `wire.rs`, the fixtures and the Swift types together.
- Tests must not read files from the checkout at run time: the test host is the app, so macOS shows a folder-access prompt when the repo is in Documents, and the run hangs until someone answers. Bundle fixtures into the test target.

### UI ↔ engine boundary

The engine exposes `nonisolated let events: AsyncStream<EngineEvent>`. `DownloadListViewModel` (`@MainActor @Observable`) drains it in `bootstrap()` and merges `EngineEvent.added/.stateChanged/.snapshot/.removed/.settingsChanged` into a `DownloadRowItem` array for the SwiftUI list. Snapshots are merged on top of the persisted `Download` so live values (speed, ETA) overlay terminal facts.

UI mutations always go through engine actor methods (`pause/resume/cancel/remove/pauseAll/...`) — never mutate `Download` from the UI side.

### Resume semantics

`Download` persists `chunks: [Chunk]` with `bytesWritten` per chunk. On `loadPersistedAndResume`:

- Nothing is running at load, so a row persisted as `downloading` (crash, force-quit, lost shutdown write) is normalised: to `queued` when `resumeOnLaunch` is true (default), to `paused` when false. The scheduler only starts `queued` rows; without this the row read "Downloading" forever.
- **Progress is saved every 5 s while an HTTP download runs** (`DownloadEngine.startSavingProgress`, both engines), so a crash or force-quit loses seconds, not hours. Jobs otherwise report a state only when it changes. The order matters: take the record, `fsync` the partial, then save, so the queue never claims bytes that aren't on disk. `DownloadStore.saveProgress` ignores a save that arrives after a pause or removal.
- The Coordinator skips the probe + plan steps when `totalBytes` is already known and `chunks` is non-empty.
- Recorded progress counts only if the partial is on disk at full size. Otherwise the pieces are reset and re-downloaded — a recreated sparse partial would be zeros the records call downloaded. If every piece is complete, the partial is gone and the final file already sits at the destination with the right size (state write lost after the move), the record is marked completed instead of producing a "(2)" copy.
- Workers send the recorded `etag` (or `lastModified`) as `If-Range` so a changed file fails-fast instead of corrupting the partial.
- **Transient errors never fail a download.** `isRetryable` is a deny-list: only bad/unsupported URL, auth required/cancelled, certificate errors, file-not-found/no-permission and `cancelled` are permanent; everything else (DNS, TLS cut short, `dataNotAllowed`, …) retries. `Chunk.attempts` resets whenever the piece writes bytes, split halves start at 0, and every run starts with a fresh budget, so the attempt cap only catches pieces that fail *without* progressing. No-Range (single-stream) downloads retry up to 5 times from byte 0.
- **Stalls wait, not fail.** After the stall watchdog's 3 restarts the coordinator parks the download as `paused` with "Waiting to retry — no data received." and the engine retries it after 30 s, 1 min, 2 min, then every 5 min. Pausing a waiting row stops the retries; a manual resume or a completion resets the backoff.

### BitTorrent (`Macget/Engine/Torrent/`)

The third `DownloadKind`. `TorrentJob` is the structural twin of `MediaExtractionJob` — it drives an external process and reports through the same `onStateChange`/`onSnapshot` callbacks, so the list view renders torrent rows with no restructuring. Progress rides on a single synthetic `Chunk`, exactly as media does.

- **aria2 is not bundled.** Unlike the static `ffmpeg`/`yt-dlp` builds in `Vendor/bin`, aria2 links against `openssl@3`, `libssh2`, `c-ares`, `sqlite`, and `gettext`, so vendoring it would mean re-pathing and notarizing five dylibs. `TorrentToolLocator` finds a system copy and `TorrentToolInstaller` installs one via Homebrew on demand. Side benefit: MacGet never redistributes aria2, so its GPL carries no obligation here.
- **One daemon for all torrents.** `Aria2Daemon` is a singleton actor: lazy start on the first torrent, `aria2.shutdown` when the last goes inactive and at app termination (wired into `suspendAllForShutdown`). RPC binds to **loopback only** on an ephemeral port with a fresh 256-bit secret per launch.
- **Torrent jobs hold a slot only while downloading.** Paused, failed and cancelled jobs are dropped from `DownloadEngine.torrents`; a paused or failed job also removes its GID from aria2 (data and `.aria2` control file stay), so Resume re-adds it through the scheduler instead of hitting "InfoHash … is already registered". A completed (seeding) job keeps running but doesn't count against `maxConcurrentDownloads`.
- **MacGet owns the queue, not aria2.** `--save-session`/`--input-file` are deliberately absent: `queue.json` is the source of truth and MacGet re-adds torrents itself, so letting aria2 restore its own session would register each info hash twice and aria2 fails the duplicate outright. Resume comes from `--continue=true` plus the `.aria2` control file, with `--bt-save-metadata` so a resumed magnet needn't re-fetch metadata.
- **Magnets have a metadata phase.** The first GID downloads only the metainfo (a few hundred KB) and reaches `complete` with `completedLength == totalLength` — indistinguishable from a finished download. `isAwaitingMetadata` suppresses completion and byte reporting until `followedBy` hands off to the real GID; the metainfo totals are then cleared so the child's real size replaces them. Getting this wrong marks a 6 GB torrent "Completed" at 500 KB.
- **Ports are ranges, not single values** (`6881-6890`). A single value makes aria2 fail with "Errors occurred while binding port" whenever another client holds it. The one exception is a port the router forwarded: with `torrentAutoPortMapping` (default on) `Aria2Daemon` picks the first locally free port in the range, maps it TCP+UDP via NAT-PMP (`PortMapper`, RFC 6886; renewed at half the lifetime, deleted at shutdown) and passes that single port to `--listen-port`/`--dht-listen-port`. The result rides on torrent snapshots as `torrentPortStatus` (`.open` / `.closedNoMapping` / `.unknown`). PCP-only routers aren't spoken to — they report closed. A different external port than requested is released and reported closed, because aria2 can only announce the port it listens on.
- **DHT bootstraps from `router.bittorrent.com:6881`** (`--dht-entry-point`, plus `--dht-entry-point6` with IPv6 DHT) and keeps its routing table in Application Support/Macget (`dht.dat`, `dht6.dat`), so it doesn't start cold every launch.
- **Bundled trackers:** `TorrentTrackers.bundled` holds ~20 long-lived public trackers (UDP plus some HTTP(S) for UDP-blocking networks), injected into non-private torrents only. Tracker timeouts are 10 s connect / 15 s response.
- **`--bt-request-peer-speed-limit` is a discovery ceiling, not a bandwidth cap.** aria2 stops
  looking for more peers above it. It is set to `100M` — above any consumer link — because the
  previous `10M` was only ~80 Mbps and silently stopped peer discovery at 8% of a gigabit link —
  the same class of defect as aria2's own 50K dial-up default, just ~200x higher and still wrong.
- **There is no `--dht-listen-port6`.** `--dht-listen-port` covers IPv4 DHT, IPv6 DHT and UDP
  trackers. IPv6 DHT needs `--enable-dht6` *plus* `--dht-listen-addr6`, which aria2 requires to be
  a global unicast address of the host — so `Aria2Daemon` discovers one via `getifaddrs` and emits
  neither flag when the Mac has no IPv6.
- **MacGet decides tracker injection itself, per download.** aria2 disables DHT for a `private`
  torrent on its own, but honours `--bt-tracker` regardless — a supplied tracker is user intent to
  aria2. `TorrentMetainfo` reads the flag from bencode (aria2's `tellStatus` never reports it), and
  it must stay a structural parser: `info.pieces` is raw SHA-1 and will eventually contain the
  literal bytes `7:privatei1e`.
- **`--bt-max-open-files` stays at aria2's default of 100** — macOS's soft `RLIMIT_NOFILE` is 256
  and `Process` can't raise it for the child, so a larger value fails at open() time.
- Torrents are gated behind `AppSettings.torrentsEnabled` (off by default) and a first-run acknowledgement — unlike media extraction, which is switched on silently. BitTorrent uploads on the user's connection, so it always asks.

### Connection bonding (`Macget/Engine/Bonding/`)

Uses several internet links at once (Wi-Fi + USB-tethered phone). Off by default (`AppSettings.bonding`); off, or fewer than 2 usable enabled links, is exactly the pre-bonding behavior.

- **URLSession can't pin to an interface on macOS**, so workers on non-default links use `NWPinnedTransport` (`NWConnection` + `requiredInterface`, hand-rolled HTTP/1.1 via the pure `HTTPResponseParser`). Default-link workers stay on URLSession, untouched. The transport keeps a keep-alive pool: a connection returns to it only after a fully framed response *and* after the body stream finished. Redirects are followed on the same link (max 5), `Authorization`/`Cookie` are stripped when scheme/host/port change, and https→http drops the link for that download.
- `BondingPolicy.quotas` splits the existing 1...16 thread budget across links (>=2 per link) — bonding never adds threads. There is no speed weighting; work stealing gives the faster link more pieces.
- **Link reachability is probed, not inferred.** `NWPathMonitor(requiredInterface:)` doesn't exist on the SDK, so `NetworkLinkMonitor` proves each interface reaches the internet with a TCP connect to `captive.apple.com:80` pinned via `requiredInterface` (5 s timeout), re-run on path change and every 30 s, results debounced 2 s. A link that is up is dropped only after **2 consecutive** failed probes (`LinkProbeHysteresis`) — a saturated tether can miss one connect, and dropping it restarts aria2 twice — and each probe has an 8 s backstop so one stuck in `.preparing` can't block re-probing. Probes run even with bonding off (a cheap TCP connect per interface every 30 s) because the toolbar shows detected links regardless. A network that blocks outbound port 80 to that host shows no bondable links. Engine online/offline still comes from the main path monitor (`LinkSnapshot.isOnline`).
- **A pinned-link failure only drops that link from that download.** 401/403/redirect-loop/200-instead-of-206/Content-Range mismatch become `ChunkError.linkRejected` (`.rejectedByServer`, out for the rest of the run); a TLS failure is also `linkRejected` but with `serverRefused: false`, so it shows as `.down` rather than `.rejectedByServer` (still out for the rest of the run); connection errors become `.linkTransport` strikes (3 in 30 s excludes the link as `.down`, re-admitted when it reappears). Neither prompts for credentials, triggers `restartFromScratch`, feeds `noteRapidFailure`, or writes `HostCapStore`. Turning a link or bonding off mid-download cancels its pinned workers immediately.
- **Host demotion judges the default link on its own throughput while bonding** (0 if it has carried nothing), never aggregate speed. Aggregate would hide a dead default link behind a healthy phone and write a `HostCapStore` entry against a blameless server.
- Any proxy (app or system) disables bonding for that download — the pinned transport has no proxy support and must not bypass one. Only range-capable http(s) downloads bond.
- **Torrents don't bond unless `AppSettings.bondTorrents` is on** (default off, separate from `bonding`). With it off no `--multiple-interface` is passed and link changes never restart aria2. With it on: aria2 `--multiple-interface=<IPv4s>` is launch-only, so a change in the bonded address set shuts the daemon down and restarts downloading/queued torrents (`DownloadEngine.enqueueTorrentBonding`, serialized and fire-and-forget — callers never wait out a restart; `TorrentRestartPlan` is the pure decision, and `shouldStartNow` re-checks each status after the daemon shutdown so a pause during it wins). App termination sets `isShuttingDown`, awaits the restart chain, and stops aria2 whenever it is running; aria2 also gets `--stop-with-process=<MacGet pid>` as a backstop. Paused, seeding and failed jobs are dropped, not restarted — a link change ends seeding early, and resuming a paused torrent re-adds it. A failed launch retries without the flag (`Aria2Daemon.isBondingFallbackActive`). Per-link torrent stats come from `nettop -L 1 -x -n -p <aria2 pid> -J interface,bytes_in` (5 s kill timer, first sample discarded), apportioned by per-torrent speed and flagged `isEstimate` with >1 torrent. The spec's "per-connection split unavailable" notice is not implemented: when `nettop` yields nothing usable the attributor simply reports no links. Whether aria2 really spreads BT traffic across both interfaces is **not yet hardware-verified**.
- **UI:** the main window toolbar shows a "Wi-Fi + iPhone ⌄" button (`ConnectionsToolbarButton`) whenever >=1 link is detected, opening `ConnectionsPopover` with the Combine switch, live split and per-link toggles; Settings ▸ Network has the same controls. `LinkStat` is live-only, never persisted.
- **Settings have one writer:** `AppEnvironment.updateSettings` calls `onSettingsChanged`, which mirrors into the shared `SettingsViewModel`; UI edits go through `SettingsViewModel.edit {}`. Never write `AppEnvironment.settings` directly.

### Main window (`Macget/Views/Main/`)

Design reference: `docs/design/2026-12-friendly-ui/` (Main, Night, AddLink, Connections, States, Empty, AppIcon, Small). The rule is plain language, no jargon: a person who has never heard of "threads" or "chunks" should understand every screen.

- **Structure.** `MainWindowView` is a `NavigationSplitView`: `SidebarView` (Downloads, Finished, Needs a look, then Discover ▸ Free books, with a "N downloading · speed" footer) and one detail page per `SidebarPage`. The toolbar holds the title/subtitle, `CommandBar` (add a link or search, ⌘L), the Connections button and "Pause all". Standard window chrome: no hidden title bar.
- **`DownloadsLayout.make(items:hostLimits:)` is the one place rows are bucketed** (downloading / paused / up next / finished / needs a look). It is pure and unit-tested; pages only render it. Waiting rows (paused with an error starting "Waiting") live only in Needs a look, with a notice on the Downloads page. Host-limited downloads (`HostLimitWatcher` polls `engine.inspection`) and torrents with a closed port show on both pages.
- **Downloads page.** The selected download (first by default) is `HeroDownloadCard`: big figures, thick bar, a collapsed-by-default Details box with `SegmentMapView` (squares), `SpeedBarsView` ("Speed over the last minute") and `ConnectionDetails`. Other downloads are compact rows. "Up next" keeps drag reordering; "Start now" is `setPriority(.high)` + `move(.top)` — the engine has no force-start, so it reads "Start next" when every slot is busy.
- **Copy lives in pure, tested types:** `StatusCopy` (Needs a look status, message and buttons), `PlainTime`/`PlainBytes`/`DownloadFigures`/`PlainLinks` (`PlainLanguage.swift`). Change wording there, not in views, and update the tests that pin it. A status colour always comes with an icon (`StatusLabel`).
- **Theme.** `ThemePalette.paperInk` (paper/ink neutrals, one blue `#2440E6`, `#8FA2FF` on night) is pinned by `ThemePaletteTests` with AA contrast checks. System font; numbers use `.monospacedDigit()`. No grain, no gradients on surfaces. Tokens are on `ResolvedTheme` via `@Environment(\.theme)`.
- **App icon.** `Resources/Branding/macget-icon.svg` (≥ 64 px) and `macget-icon-small.svg` (16/32 px cut: wider streams, no shadow, thicker rim). The ground's top is lifted to `#4A4A56` with a white rim so the tile separates from a black desktop and the dark Dock. Regenerate PNGs with `scripts/render-icons.sh`; `MacGetLogo` draws the same geometry in-app.
- **Demo mode** (`Views/Preview/DemoMode.swift`, Debug only): `-MacgetDemoData YES` loads `PreviewFixtures` (the mockup's data) without bootstrapping the engine; `-MacgetDemoSet main|states|empty`, `-MacgetDemoPage …`, `-MacgetDemoDetails YES`, `-MacgetDemoOpen connections|addLink|settings`, `-appearance day|night`, and `-MacgetSnapshot out.png` (renders the window, plus `out-popover.png`, then exits).

### Book catalogs

`Macget/Services/Catalog/` is a self-contained subsystem that adds **no engine work** — a book acquisition link is an ordinary HTTPS URL, so downloading one is just `engine.add(kind: .httpFile)`.

**Three backends, one model.** Everything produces a `CatalogFeed`, and `CatalogService` dispatches on `CatalogSource.kind` so `BookBrowserModel` never branches. Two of the three exist because the obvious OPDS endpoints don't work — verified against the live services, not assumed:

- **`.gutendex`** → Project Gutenberg. Its *own* OPDS search returns **navigation** entries (one `/ebooks/<id>.opds` sub-feed per result), so getting a download link would cost a request per book — and those per-book feeds were returning 504s. `search.opds2` is a 404. Gutendex returns every format's direct URL inline, which is what a grid needs.
- **`.archiveOrg`** → Internet Archive. **IA retired its OPDS BookServer; `bookserver.archive.org` no longer resolves at all.** Replaced by `advancedsearch.php?output=json` (browse/search) plus `metadata/<id>/files` (per-item file list). File lists are fetched lazily on selection — resolving them for a 50-result page would mean 50 extra requests. `CatalogService.resolveAcquisitions` is that hook, and is a no-op for the other kinds.
- **`.opds`** → everything else, including user-added Calibre servers. `OPDSParser` is pure and synchronous so every branch is fixture-testable; it handles OPDS 1.2 (Atom XML, via a streaming `XMLParser` delegate with namespace processing *off* — matched by stripped local name so `dc:language`/`dcterms:language`/`language` all work) and OPDS 2.0 (JSON). `OPDSClient` sends an explicit `Accept` header because several catalogs content-negotiate to HTML otherwise, and resolves relative hrefs against the *final* (post-redirect) URL.

Standard Ebooks ships as a built-in but **disabled**: every one of its OPDS feeds (`/feeds/opds`, `/all`, `/new-releases`) returns 401 to anonymous clients — access is a Patrons Circle donor benefit. Hence `CatalogStore` tracks *both* explicitly-enabled and explicitly-disabled built-in IDs, so a built-in's shipped default applies until the user expresses a preference.

Other invariants:

- `AcquisitionLink.isDownloadable` is the single gate: direct-download rel, no price, http(s), recognized format. DRM fulfilment documents are parsed and displayed but never fetched — the href is a license token, not a book. This matters most on archive.org, which lists `LCP Encrypted EPUB` / `ACS Encrypted PDF` right beside the free files.
- `URLSessionFactory.metadata` (not `.shared`) backs all catalog requests. `.shared` sets `waitsForConnectivity = true` and `timeoutIntervalForResource = .infinity` — correct for a multi-gigabyte download, but it makes a dead catalog URL spin forever behind a UI spinner.
- `AppEnvironment.addBook` deliberately bypasses `add(url:)`/`MediaURLClassifier`: a catalog acquisition link is already a known book file, and MacGet names it `Title - Author.epub` because catalogs routinely serve `2701.epub`.

## Conventions

- Use `Log.app/engine/ui/net` from `Supporting/Logger+MacGet.swift` (subsystem `com.macget`). Don't `print`.
- New persisted state on `Download`/`Chunk`/`AppSettings`: keep the type `Codable` and `Sendable`. The store rewrites the whole queue file on every (debounced) flush — be aware when adding very large fields.
- Engine, Coordinator, FileWriter, SpeedMeter, DownloadStore are all actors. Mutating them from the UI goes through `Task { await engine.foo() }`. ViewModels are `@MainActor @Observable`.
- Threads are bounded to **1–16** (`Download.maxThreadCount`; `Download.init` clamps, `ChunkPlanner` re-clamps, `AppSettings` clamps). Piece count is separate and larger — up to `ChunkPlanner.maxPieces` (256) from planning, and up to `SlotFiller.maxPieces` (512) once endgame splitting has run.
- Learned per-host caps (`HostCapStore`) expire after 7 days and can be cleared from Settings ▸ Network. They ratchet downward only *within* that window. Don't make them permanent again — a cap mislearned during an outage otherwise slows that host forever with no way for the user to see or undo it.
- App Sandbox is **OFF** intentionally (entitlements file). The app is not destined for the Mac App Store. Hardened Runtime + Disable Library Validation are required for Sparkle.
- Never commit notarization or Sparkle signing material: `sparkle_eddsa_priv.key`, `*.eddsa`, `.notarize.env`, `*.p12`, `*.cer` (already in `.gitignore`).

## Tests

**A unit test run is also an app launch** (the test host is `Macget.app`). `AppSupport.isIsolated` detects test runs and demo mode and gives them an empty temporary folder, so they can't load the real queue, take the user's browser captures or repoint their browser extension. Get every user-data path from `AppSupport`, never from `FileManager` directly. UI tests must launch with `-MacgetDemoData YES`.

XCTest under `MacgetTests/` (engine units plus the pure UI models: `DownloadsLayoutTests`, `StatusCopyTests`, `PlainLanguageTests`, `ThemePaletteTests`) and `MacgetUITests/` (XCUITest harness). Engine soak tests (`EndgameStressTests` E1–E3) are skipped unless `MACGET_STRESS=1` reaches the test runner — run them locally with `TEST_RUNNER_MACGET_STRESS=1 xcodebuild test … -only-testing:MacgetTests/EndgameStressTests`; they take minutes and flake on CI runners. `EngineParityTests` runs both HTTP engines (`any HTTPDownloadJob`) against a real `bench-server` and is skipped unless `MACGET_PARITY_SERVER` points at one; CI builds it and sets `TEST_RUNNER_MACGET_PARITY_SERVER`. Locally: `(cd engine && cargo build --release -p bench-server)` then `TEST_RUNNER_MACGET_PARITY_SERVER=$PWD/engine/target/release/bench-server xcodebuild test … -only-testing:MacgetTests/EngineParityTests`. If adding network-touching tests, prefer injecting a stub `URLSession` over hitting the live network — `DownloadEngine`/`DownloadCoordinator`/`ChunkWorker` all accept `session:` in their initializers.
