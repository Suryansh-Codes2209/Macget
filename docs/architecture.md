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

When the user has two usable internet links (for example Wi-Fi plus a USB-tethered phone) and has enabled bonding, the engine splits the existing thread budget across the links of a range-capable download, and the normal piece scheduler lets the faster link finish more pieces. `BondingPolicy` decides which links may be used. Extra links are pinned with `IP_BOUND_IF`; the default route is left alone. A failure on an extra link only removes that link from that download. Host demotion judges the default link on its own throughput while bonding is active. Torrents use the default route only. See the [design spec](superpowers/specs/2026-10-03-connection-bonding-design.md).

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
- The Rust engine downloads the streams yt-dlp finds, except those in fragments.
- `YtDlpRunner` drives the tool; `MediaExtractionJob` turns a page URL into
  selectable `MediaFormat`s, surfaced through `MediaPickModel` / `MediaPickSheet`.

---

## BitTorrent

`Macget/Engine/Torrent/` adds the third `DownloadKind`. The Rust engine does the
work (`engine/macget-torrent`, on our copy of
[librqbit](https://github.com/ikatson/rqbit) in `engine/vendor/`): finding
peers, moving and checking the data, seeding.

- `RustTorrents` opens it with the first torrent, on one port with one DHT for
  all of them, and closes it when the app quits.
- `TorrentJob` runs one torrent and keeps its `Download` record, as
  `RustDownloadJob` does for a file, so the list renders torrent rows unchanged.
- `PortMapper` asks the router to forward the port (NAT-PMP).

Worth knowing before touching this code:

- **MacGet owns the queue.** The engine remembers no torrents. A pause ends the
  torrent there, and a resume starts it again from what is on disk.
- **A magnet has a metadata phase.** The engine reports `resolving` until peers
  have sent the details; they are saved, so this happens once.
- **Data counts as ours only once the engine has reported progress on it**
  (`TorrentJob.ownsFiles`). Until then a file with the same name is the user's.
- **Private torrents** only use their own trackers, one at a time in the
  torrent's order, and never the DHT or MacGet's public tracker list.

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
