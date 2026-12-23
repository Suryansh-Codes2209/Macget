# MacGet architecture

This document explains how MacGet is put together — the object graph, the
download pipeline, the UI ↔ engine boundary, and resume semantics. It expands on
the summary in the project [`README.md`](../README.md); the day-to-day coding
conventions live in [`CLAUDE.md`](../CLAUDE.md).

> **Naming:** the human-facing brand is **MacGet**. Every technical identifier —
> target/scheme, bundle ID `com.suryansh.Macget`, project file `Macget.xcodeproj`,
> os.Logger subsystem `com.macget`, and on-disk paths — is lowercase **`Macget`**.
> Code in this doc uses the lowercase form because that's what the compiler sees.

The download engine is the heart of the app. Everything else is glue around it.

---

## Object graph

Constructed once in `MacgetApp.init`. `AppEnvironment`
(`Macget/App/AppEnvironment.swift`) is the dependency-injection container and owns
the long-lived collaborators:

| Component | Kind | Responsibility |
|---|---|---|
| `DownloadStore` | actor | Persists the queue as `~/Library/Application Support/Macget/queue.json`. Writes are debounced 500 ms; `flushIfNeeded()` is called explicitly at shutdown. |
| `DownloadEngine` | actor | Top-level engine. Owns all `Download` models and an `AsyncStream<EngineEvent>` the UI subscribes to. |
| `HostCapStore` | actor | Per-host parallelism memory persisted to `host_caps.json`. Learned caps ratchet downward only. |
| `UpdaterController` | class | Sparkle wrapper, gated by `#if canImport(Sparkle)` so the app builds before the SPM dependency is added. |
| `ClipboardWatcher` | `@MainActor` | Polls `NSPasteboard.general` at 1 Hz; fires a callback when a new http(s) URL appears. |
| `AppSettings` / `SettingsStore` | struct / loader | App preferences (`settings.json`, next to `queue.json`). `AppSettings` is `Codable` + `Sendable`. |

### Shutdown

`AppDelegate.applicationShouldTerminate` returns `.terminateLater` and
asynchronously calls `engine.suspendAllForShutdown()` + `store.flushIfNeeded()`
before allowing the process to exit. This must stay intact — partial-file state
and queue state desync if shutdown skips it.

---

## The download pipeline

`DownloadEngine` holds the queue and respects
`AppSettings.maxConcurrentDownloads`. Each running HTTP download is a
`RustDownloadJob` (an actor) driving one session of the Rust engine in
[`engine/`](../engine/README.md): the session moves the bytes, the job owns the
name, the disk checks, the record and the final move.

1. **Probe** — the engine sends HEAD, then falls back to `GET Range: bytes=0-0`
   (some servers 405 on HEAD), and reports the size, range support, `ETag` and
   `Last-Modified`.
2. **Disk-space check** — the job refuses the download if the bytes still needed
   exceed 95 % of free space at the destination, then tells the engine where the
   partial file goes: `<destFolder>/.<filename>.macget-partial` (sparse on APFS).
3. **Plan pieces** — 8 MiB each, up to 256, for `1...16` workers
   (`Download.maxThreadCount`), at least 64 KiB per worker. Without Range support
   there is one piece.
4. **Stream** — a finished worker takes the next piece, or splits the largest one
   in flight. Each piece gets 5 tries per worker with exponential backoff; the
   count starts again whenever bytes moved. An ignored Range, a wrong
   Content-Range and 401/403/404/407/410/451 fail at once.
5. **Finalize** — `FilenameResolver.uniqueURL` resolves "(2)", "(3)" suffixes if
   the destination collides, then `moveItem` promotes the partial file to its
   final name.

### Connection bonding

When the user has two usable internet links (for example Wi-Fi plus a USB-tethered phone) and has enabled bonding, the engine splits the existing thread budget across the links of a range-capable download, and the normal piece scheduler lets the faster link finish more pieces. `BondingPolicy` decides which links may be used. Extra links are pinned with `IP_BOUND_IF`; the default route is left alone. A failure on an extra link only removes that link from that download. Host demotion judges the default link on its own throughput while bonding is active. Torrents use aria2's launch-only `--multiple-interface`, so a link change restarts the daemon. See the [design spec](superpowers/specs/2026-10-03-connection-bonding-design.md).

### Adaptive parallelism

Modern CDNs treat naive multi-connection downloads as leech behavior. The engine
adapts at runtime instead of trusting a fixed thread count:

- **Ramp.** It starts at 2 workers and doubles once the host has accepted that many.
- **Demotion.** When 4 tries fail without progress inside 10 seconds while bytes
  still flow elsewhere (the host is rejecting parallelism), it halves its workers.
- **Throttling.** After a 429 or 503 it keeps the workers that are receiving and
  honours `Retry-After`.
- **Per-host memory.** The learned cap goes to `HostCapStore`, so future downloads
  from that host start at the right level. Caps only ratchet downward, and expire
  after 7 days.
- **App Nap defense.** A `ProcessInfo` activity is held while any download runs so
  macOS doesn't throttle CPU/network when the app is backgrounded.

### Progress reporting

The Rust engine reports every 250 ms; the job turns that into a `DownloadSnapshot`
(live progress, speed, ETA) for `DownloadEngine`. `SpeedMeter` (actor) keeps a 3-second rolling window
over `(date, totalBytes)` samples; ETA returns `nil` below 1 KB/s.

### Networking

`URLSession` moves no downloads, only small requests such as looking up a link
(`RangeProbe`). `URLSessionFactory.shared` is a single process-wide `URLSession` with
`httpMaximumConnectionsPerHost = 20`, `waitsForConnectivity = true`,
`requestCachePolicy = .reloadIgnoringLocalCacheData`, and a
`Macget/<version> (macOS X.Y)` user agent. Use it everywhere — don't construct
ad-hoc sessions. `RequestHeaderPolicy` centralizes per-request headers (Range,
If-Range, etc.).

---

## UI ↔ engine boundary

The engine exposes `nonisolated let events: AsyncStream<EngineEvent>`.
`DownloadListViewModel` (`@MainActor @Observable`) drains it in `bootstrap()` and
merges `EngineEvent.added / .stateChanged / .snapshot / .removed /
.settingsChanged` into a `DownloadRowItem` array for the SwiftUI list. Snapshots
are merged *on top of* the persisted `Download` so live values (speed, ETA)
overlay terminal facts.

UI mutations always go through engine actor methods
(`pause / resume / cancel / remove / pauseAll / …`) — the UI never mutates a
`Download` directly. From the view side that's `Task { await engine.foo() }`.

---

## Resume semantics

`Download` persists `chunks: [Chunk]` with `bytesWritten` per chunk. On
`loadPersistedAndResume`:

- If `resumeOnLaunch` is true (the default), queued/downloading items are
  scheduled normally. The engine probes again and continues from the recorded
  pieces if the file is still the same.
- If false, anything that was `downloading` is moved to `paused`.
- Workers send the recorded `etag` (or `lastModified`) as `If-Range`, so a file
  that changed server-side fails fast instead of corrupting the partial.

---

## Media downloads

`Macget/Engine/Media/` adds video/streaming support layered on top of the core
engine:

- `MediaToolLocator` / `MediaToolInstaller` find or install the bundled
  `yt-dlp` + `ffmpeg`/`ffprobe` (shipped under `Contents/Resources/bin` by the
  release build's "Embed Media Tools" phase).
- `YtDlpRunner` drives the tool; `MediaExtractionJob` turns a page URL into
  selectable `MediaFormat`s, surfaced through `MediaPickModel` / `MediaPickSheet`.

---

## BitTorrent

`Macget/Engine/Torrent/` adds the third `DownloadKind`, layered the same way
media is:

- `TorrentToolLocator` / `TorrentToolInstaller` find or install `aria2c`.
  Unlike `yt-dlp`/`ffmpeg`, aria2 is **not** bundled — it links against
  `openssl@3`, `libssh2`, `c-ares`, `sqlite`, and `gettext`, so vendoring it
  would mean re-pathing and notarizing five dylibs. It's installed via Homebrew
  on demand instead, which also means MacGet never redistributes GPL software.
- `Aria2Daemon` owns a single `aria2c` process shared by every torrent: lazy
  start, RPC on **loopback only** with an ephemeral port and a fresh 256-bit
  secret per launch, and a clean `aria2.shutdown` on app termination.
- `Aria2RPCClient` speaks JSON-RPC (`addUri`, `addTorrent`, `tellStatus`,
  `pause`/`unpause`/`forceRemove`, `changeGlobalOption`). Every numeric field on
  the wire is a decimal *string*.
- `TorrentJob` is the structural twin of `MediaExtractionJob`, reporting through
  the same `onStateChange`/`onSnapshot` callbacks so the list renders torrent
  rows unchanged.

Two invariants worth knowing before touching this code:

- **MacGet owns the queue, not aria2.** `--save-session`/`--input-file` are
  deliberately unused: `queue.json` is the source of truth and MacGet re-adds
  torrents itself, so letting aria2 restore its own session registers each info
  hash twice and aria2 rejects the duplicate. Resume comes from `--continue`
  plus the `.aria2` control file.
- **A magnet has a metadata phase.** Its first GID downloads only the metainfo
  and reaches `complete` with `completedLength == totalLength` — identical in
  shape to a finished download. `TorrentJob.isAwaitingMetadata` suppresses
  progress and completion until `followedBy` hands off to the real GID.

Peer discovery, IPv6 DHT, and private-tracker handling each needed tuning that
isn't obvious from the flag names alone. `--bt-request-peer-speed-limit` is a
discovery ceiling, not a bandwidth cap — aria2 stops looking for new peers once
it's above that number — so the old `10M` (~80 Mbps) was silently capping
discovery at 8% of a gigabit link; it's now `100M`, and `--bt-max-peers` tracks
`AppSettings.torrentMaxPeers` (default 200) instead of the hardcoded 100 it
used before `TorrentEngineOptions.init(settings:)` started threading it
through. IPv6 DHT is all-or-nothing: `--enable-dht6` and `--dht-listen-addr6`
are emitted together or not at all, gated on both `torrentDHTEnabled` and a
global-unicast IPv6 address actually being present, because `Aria2Daemon`
has to discover that address itself via `getifaddrs` — there is no
`--dht-listen-port6` in aria2, so `--dht-listen-port` alone covers IPv4 DHT,
IPv6 DHT, and UDP trackers. Private torrents get an explicit gate rather than
trusting aria2 to keep them off public trackers: aria2 turns off DHT for a
`private` torrent on its own but still honors `--bt-tracker` unconditionally,
and `tellStatus` never reports the flag back, so `TorrentMetainfo` reads it
directly out of the bencode (deliberately as a structural parser, since
`info.pieces` is raw SHA-1 that can itself contain the literal bytes
`7:privatei1e`) and `TorrentTrackers` uses that to decide whether MacGet's
compiled-in public tracker list gets appended at all.

---

## Browser capture

`BrowserExtension/` (Chromium + Firefox) and `MacgetCaptureHost/` implement
native-messaging download capture. `NativeMessagingInstaller` registers the host;
`MacgetURLScheme` + `CaptureInbox` / `CaptureRequest` route captured URLs into the
add-download flow. `DownloadServicesProvider` exposes the macOS Services /
drag-and-drop entry points.

---

## Concurrency model

- `DownloadEngine`, `RustDownloadJob`, `SpeedMeter`,
  `DownloadStore`, and `HostCapStore` are **actors**.
- View models are `@MainActor @Observable`.
- New persisted state on `Download` / `Chunk` / `AppSettings` must stay `Codable`
  **and** `Sendable`. The store does a naive read-modify-write of the whole queue
  file, so avoid adding very large fields.
- Threads/chunks are bounded to **1–16** (`Download.maxThreadCount`) at every layer (`Download.init` clamps,
  the Rust engine re-clamps, `AppSettings` clamps).

---

## Testing

How bytes are moved is tested in Rust (`cd engine && cargo test --workspace`),
against a local `bench-server` that can throttle, stall, cut, redirect and ask
for passwords. XCTest under `MacgetTests/` covers the app's side: the job and the
queue around a scripted engine session, `FilenameResolver`, `RangeProbe`,
`RequestHeaderPolicy`, `HostCapStore`, media, torrents and the UI models.
`EngineServerTests` runs real downloads from `bench-server` through the linked
engine. `MacgetUITests/` holds the XCUITest harness.

Tests never hit the live network: inject `startSession:` into `DownloadEngine` or
`RustDownloadJob`, or a stub `URLSession` into `RangeProbe`.
