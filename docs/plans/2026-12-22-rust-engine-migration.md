# Rust HTTP engine migration plan

Date: 2026-12-22. Status: proposal, nothing implemented. Applies to `main` at `b43234f` (app 1.7.0, build 8).

This plan moves MacGet's HTTP download engine from Swift (`Macget/Engine/`) to the Rust engine in `engine/macget-core`, in small PRs, ending with a release where Rust is the default and a later one where the Swift HTTP engine is deleted. Media (yt-dlp) and torrents (aria2) stay in Swift throughout.

Things I read versus assumed are marked. Anything tagged **(assumed)** or **(unverified)** needs a check before the PR that depends on it.

## 1. Summary of the recommendation

- **Boundary:** link `macget-core` into the app as a static library behind a small hand-written C ABI that carries JSON messages (a new `engine/macget-ffi` crate). The same message protocol is exposed by `macget-rs` as JSON lines, so tests and the benchmark drive the engine without the app. Not UniFFI, not a helper process (section 4 gives the reasons).
- **Ownership:** Swift keeps the queue, `queue.json`, `Download.chunks`, filenames, disk-space checks, finalize, checksum, credentials, `HostCapStore`, stall backoff timers, link monitoring and all UI. Rust owns one run of one download: probe, plan, connections, retries, demotion, stall restarts, writes into a partial file whose path Swift chose.
- **Coexistence:** both engines implement one Swift protocol. A pure `EngineRouter` picks per download. Anything Rust cannot do yet (proxy, bonding, unknown size, Digest/NTLM) routes to Swift. A Rust-side failure of kind `internal` or `unsupported` restarts the same download on Swift from the persisted pieces. This works because both engines use the same partial file name and the same piece model.
- **Release:** 1.8.0 ships Rust linked but off, with a visible "beta" toggle. 1.9.0 flips the default after dogfood criteria are met. 2.0.0 deletes the Swift HTTP engine. One Sparkle channel throughout; no beta feed.
- **Effort:** roughly 30 to 40 focused days across 18 PRs (section 6).

## 2. What the Rust engine does today

Read from `engine/macget-core/src/{engine,net,plan}.rs`, `engine/macget-rs/src/main.rs`, `engine/bench/README.md`.

- One entry point: `engine::download(Options) -> Report`. It runs to completion or returns an `anyhow` error string. No handle, no cancel, no events, no progress.
- Probe: HEAD, then `GET Range: bytes=0-0`. Reads `Content-Length`, `Accept-Ranges`, `ETag` only.
- Plan, steal, endgame split, demotion, retry backoff and bonding quotas are ported from Swift with the same constants (`plan.rs`).
- hyper 1.x, HTTP/1.1 and HTTP/2 by ALPN, rustls with the ring provider and `rustls-platform-verifier`. HTTP/2 workers are streams on up to `h2_conns` shared connections (`net.rs` `Pool`).
- `IP_BOUND_IF` pinning for a static list of interfaces given at start.
- `pwrite` from each worker, 1 MiB buffer, flushed every 250 ms.
- 429/503: cap drops to the number of workers streaming, `Retry-After` in delta-seconds (capped 300 s), unstarted pieces are merged.
- Timeouts: connect 10 s, response head 15 s, body idle 20 s. Ramp 2, 4, 8, 16.
- Stall: 30 s without bytes restarts workers, three times, then sleeps 30/60/120/300 s in-process up to six times, then errors.
- Finish: `fsync`, then `rename` of `.<name>.macget-partial` onto the output path (overwrites whatever is there).
- The partial is opened with `truncate(true)` every time (`engine.rs:698`), so nothing can resume.

## 3. Gap analysis

"Port" means the behaviour must exist in Rust before Rust can be the only engine. "Swift" means it stays in Swift around the engine and Rust only needs to expose a hook. "Route" means the router sends such downloads to the Swift engine until the gap is closed.

### 3.1 Lifecycle and state

| Behaviour | Swift today | Rust today | Decision |
|---|---|---|---|
| Pause, cancel, shutdown suspend | `DownloadCoordinator.pause/cancelAndDiscard/suspend` (`DownloadCoordinator.swift:299-335`) cancel tasks and await them before reporting state | None. `download()` cannot be stopped | **Port.** Session handle with `cancel`; the engine joins every worker and emits a final `stopped` event carrying the exact piece table. `AppDelegate.applicationShouldTerminate` depends on that being awaited |
| Resume from persisted `chunks` | Skips probe and plan when `totalBytes` and `chunks` exist (`:346`, `:407`); validates the partial is on disk at full size, else resets pieces (`:416-430`); adopts an already-moved file (`:417-426`) | Always truncates and replans | **Port** the engine half: accept a piece table, open without truncating, refuse if file length differs from total. **Swift** keeps the three validation branches; it owns the records |
| Who persists pieces | `Download.chunks` in `queue.json` via `DownloadStore` (debounced 500 ms) | n/a | **Swift.** Rust reports pieces in progress events; the adapter maps them onto `Chunk`. `Chunk.id` is a `UUID`, Rust ids are `u64`: the adapter keeps a per-run map |
| Fresh attempt budget per run, attempts reset on progress | `:401`, `reportBytes` `:837` | Per-run budget and reset on progress exist (`engine.rs:780-786`) | Already equivalent |
| Collapse pieces on completion | `collapseChunksForCompletion` `:1095` | n/a | **Swift** |
| Progress snapshots at 250 ms, speed, ETA | Publish loop `:862`, `SpeedMeter` (3 s window, ETA nil under 1 KB/s) | Internal 250 ms tick, 3 s sample window, nothing emitted | **Port** a `progress` event (bytes, pieces, workers, cap, per-link bytes). **Swift** keeps `SpeedMeter` so UI numbers are computed exactly as now |
| Inspector and diagnostics | `inspectionSnapshot`, `diagnosticsReport`, `ThreadLimitReason` (`DownloadInspection.swift`) | `Report` at the end only | **Swift** builds both from the last progress event. Rust must report which limit binds (user, learned cap, demoted, throttled, ramp) |
| Live thread-count change | `adjustThreadCount` `:1504` | Fixed at start | **Port** a `set_connections` command (small: change `cap`, call `fill_idle_slots`) |

### 3.2 HTTP semantics

| Behaviour | Swift today | Rust today | Decision |
|---|---|---|---|
| Redirects | URLSession follows them itself. The pinned path follows up to 5, strips `Authorization`/`Cookie` when scheme, host or port change, refuses https to http (`ChunkWorker.swift:163-181`) | None. A 302 is a retryable "HTTP 302" until attempts run out | **Port.** Resolve at probe, keep the final URL for workers, re-resolve from the original once if the final URL later answers 401/403/404 (expiring signed URLs). Same stripping and downgrade rules as the pinned path |
| `If-Range` | ETag, else Last-Modified (`ChunkWorker.swift:109-113`) | ETag only; Last-Modified is not even read | **Port** |
| File changed on server | 200 to a ranged request with a validator restarts once from byte 0 (`handleRunError` `:1128`, `restartFromScratch` `:1182`) | Fatal "server refused Range (HTTP 200)" | **Port** a typed `validator_changed` failure. **Swift** keeps the restart-once policy |
| Probe metadata | `Content-Disposition` (incl. `filename*`), `Content-Type`, `Last-Modified` (`RangeProbe.swift`) | Not read | **Port** as raw header strings in the `probed` event. **Swift** keeps parsing, `FilenameResolver.sanitize`, `ensuringExtension` |
| Auth: 401/407 | `RangeProbeError.authRequired` / `ChunkError.authRequired`, `onAuthRequired` prompts, `CredentialStore` (keychain), URLSession answers Basic, Digest, NTLM challenges (`ChunkWorker.swift:353-372`) | 401/407 are fatal strings; no credentials | **Port** Basic (preemptive only over TLS, as the pinned path does) and a typed `auth_required` failure. **Swift** keeps the store and prompt. **Route** Digest/NTLM: on a 401 whose challenge is not Basic, fall back to Swift. Whether to port Digest or drop NTLM is an owner decision (section 9) |
| Per-download headers | `Download.requestHeaders` (Cookie, Referer, User-Agent from browser capture), sanitised by `RequestHeaderPolicy`, applied before Range | Only `User-Agent` and `Accept: */*` | **Port** a header list in the start spec. **Swift** keeps the policy and redaction |
| Cookies | The session is `URLSessionConfiguration.default`, so it uses the shared cookie store: `Set-Cookie` on a redirect is sent on the next hop **(assumed from the default configuration; no cookie code exists in the app)** | None | **Port** an in-memory jar scoped to one download's redirect chain. No persistent store |
| User-Agent | `Macget/<version> (macOS X.Y)` (`URLSessionFactory.swift:86`) | `macget-rs/0.1 (POC)` | **Swift** passes the string; servers must not see a different product |
| No-Range, known size | Single stream, no `Range` header, up to 5 attempts from byte 0, truncation detected (`runSingleStream` `:487-575`) | One piece without `Range`, restarts from 0 on retry | Roughly equivalent. **Port** the truncation check as a typed error and cover it in parity tests |
| Unknown size | Unbounded single stream, size recorded at EOF (`:363-367`, `:560-565`) | Hard error (`engine.rs:677`) | **Route** to Swift at first (the `probed` event says `total: null`), **port** before Swift removal |
| 429/503 | `ChunkError.serverBusy`, `Retry-After` in seconds or HTTP-date, capped 120 s (`RetryAfter.swift`, `:167`) | Seconds only, capped 300 s; also lowers the cap and merges pieces | **Port** HTTP-date and pick one cap (suggest 120 s). The cap-lowering stays; it is why Rust finishes OVH |
| Terminal statuses | 401, 403, 404, 410, 451 (`:1262`) plus 407 via auth | 401, 403, 404, 407, 410, 451 | Equivalent |
| Transient errors never fail | Deny-list `isRetryable` (`:1231`): only bad URL, auth, certificate, cancelled are permanent | Everything not fatal is retryable, but certificate failures are too (they surface as connect errors) | **Port** a typed `tls_certificate` failure so a bad certificate fails fast instead of burning 25 attempts |
| HTTP/3 | Opted in per request (`assumesHTTP3Capable`) | None | Not ported. Rust's HTTP/2 already beats Swift on the measured hosts. Record as a known difference |
| Content-Encoding | URLSession advertises gzip/br and decodes transparently; the pinned path sends `Accept-Encoding: identity` | Sends no `Accept-Encoding` | No work. Add `identity` explicitly for clarity |
| `waitsForConnectivity` | URLSession waits for a path | Connect fails and retries with backoff | No port. `DownloadEngine.handleNetworkPath` already pauses on offline |

### 3.3 Limits and learning

| Behaviour | Swift today | Rust today | Decision |
|---|---|---|---|
| Global speed limit | `RateLimiter` token bucket shared by all downloads, consumed after each write (`RateLimiter.swift`, `ChunkWorker.swift:296`) | None | **Port** as one process-wide bucket inside the library, set by a `set_rate_limit` call. This is one reason to stay in-process |
| `HostCapStore` | Loaded before planning (`:391`), written on demotion (`:770`), 7-day expiry, clearable in Settings | Demotes in-session only | **Swift** keeps the store. Rust takes `initial_cap` and emits `cap_learned`. Whether a 429-driven cap is also recorded is an owner decision |
| Demotion | `DemotionPolicy`, judged on the default link's own throughput while bonding (`:738-774`) | Same rule; only link 0 feeds it, but throughput is aggregate | **Port** the per-link throughput detail together with bonding |
| Stall parking | After 3 restarts the coordinator parks as `paused` with "Waiting to retry"; `DownloadEngine.scheduleStallRetry` retries at 30 s, 1 min, 2 min, 5 min; a manual pause stops it (`DownloadEngine.swift:963-989`) | Sleeps in-process, gives up after 6 parks | **Swift** keeps parking and the timers. Rust must emit `stalled` after the third restart and stop; its in-process sleep loop is removed |
| No upward probe vs ramp | Opens at full count | 2, 4, 8, 16 ramp | Deliberate difference, keep |
| Retries per piece setting | `AppSettings.maxRetriesPerChunk` (1 to 10) | `Options.max_attempts` | **Swift** passes it |
| Request timeout setting | `AppSettings.requestTimeoutSeconds` feeds `timeoutIntervalForRequest` | Fixed 10/15/20 s | **Swift** passes it as the body-idle timeout; keep connect and head fixed. Minor decision |
| Quiet hours, max concurrent, priority, network pause | `DownloadEngine` | n/a | **Swift**, untouched |

### 3.4 Disk and files

| Behaviour | Swift today | Rust today | Decision |
|---|---|---|---|
| Disk-space preflight (95%) and periodic check (98%, about every 5 s) | `preflightDiskShortfall` `:222`, `checkDiskSpaceIfDue` `:927`, using `volumeAvailableCapacityForImportantUsage` | None | **Swift.** The preflight runs between the `probed` event and the `begin` command; the periodic check runs in the adapter off progress events. Doing it in Rust with `statvfs` would give different numbers (no purgeable space) |
| Write failure (disk full) | Would surface as `FileWriterError` | `Fatal("write: ...")` | **Port** a typed `disk` failure so the adapter pauses with the existing message instead of failing |
| Partial naming | `.<filename>.macget-partial` in the destination folder (`Download.partialFileURL`) | Same name, derived from `output` | **Swift** passes the partial path explicitly; Rust stops deriving it |
| Finalize | Checksum verify, optional type subfolder, `FilenameResolver.uniqueURL` ("(2)" suffixes), `moveItem` (`complete` `:1017-1085`) | `fsync` then `rename` onto the output, overwriting | **Swift.** Rust ends at `fsync` + close and emits `done`. It must stop renaming: its rename would overwrite an existing file, which Swift never does |
| Blocking writes | `FileWriter` actor | `pwrite` on tokio worker threads | **Port** a guard: see risk R4 |

### 3.5 Network links

| Behaviour | Swift today | Rust today | Decision |
|---|---|---|---|
| Bonding transport | Default link on URLSession, others on `NWPinnedTransport` (HTTP/1.1 only) | Every bonded connection pinned with `IP_BOUND_IF`, HTTP/2 capable | Rust's is the better design; keep |
| Link set changes mid-run | `refreshLinks` every tick, `updateBonding` on settings change (`:1418`, `:1483`) | Static list at start | **Port** a `set_links` command. **Swift** keeps `NetworkLinkMonitor`, hysteresis and settings |
| Pinned-link failures never fail the download | `linkRejected` / `linkTransport`, 3 strikes in 30 s, re-admission when a link reappears (`:1362-1416`) | A failure on any link counts against the piece and can fail the download | **Port** with bonding |
| Per-link stats | `LinkStat` with speed, bytes, connections, status | Per-link byte counters only | **Port** connections and status in progress events; **Swift** keeps `LinkStatBuilder` and meters |
| Proxy disables bonding | `BondingEligibility` | No proxy support at all | **Swift** router |
| Proxies | App proxy (`proxyHost`/`proxyPort`) through `connectionProxyDictionary`; with none set, URLSession uses the system proxy settings, including PAC **(assumed from URLSession defaults)** | None. Rust would connect directly and bypass a configured proxy | **Route** every download to Swift while any proxy applies (`BondingEligibility.systemProxyActive` already answers that). **Port** HTTP CONNECT later; Swift resolves which proxy applies and passes host and port |
| DNS and connect | URLSession (happy eyeballs, re-resolves) | Resolves once at start, IPv4 first, tries addresses in order under one shared 10 s timeout, so a dead first address never reaches the second (`net.rs` `connect`, `Pool::connect`) | **Port:** per-address timeout with a staggered second attempt, and re-resolve on stall restart |

### 3.6 Things that need no engine work

Queue and scheduling, `DownloadStore`, `EngineEvent` stream, clipboard, browser capture, book catalogs, completion notifications, App Nap activity token, Sparkle, media and torrent jobs. `RangeProbe` stays for the UI (`CommandBarModel`, `AppEnvironment` use it with `URLSessionFactory.metadata`).

## 4. Integration boundary

### 4.1 Options compared

| | In-process static lib, C ABI + JSON (recommended) | In-process, UniFFI | Helper process, JSON lines |
|---|---|---|---|
| New build dependencies | cargo only | cargo + uniffi + bindgen step + generated Swift | cargo only |
| Xcode change | one script phase, one linker flag, one bridging header | same plus generated sources and a module map | one script phase, copy and sign a nested binary |
| Shared rate limiter, live commands | direct | direct | needs a daemon or per-process budgets |
| Crash containment | panics caught at the task boundary and reported; an abort takes the app down | same | full |
| Appearance to the user | one process, one firewall identity | same | a second binary making connections (Little Snitch rules, Activity Monitor) |
| Shutdown | await `stopped` | same | process lifecycle, pipes, orphan handling |
| Typing | Codable structs on both sides, hand-kept in step by golden fixtures | generated | Codable, same as first column |

The message surface is small (five commands, about eight events), so generated bindings buy little, and UniFFI adds a toolchain step to a project whose contributor story is "open the project and press Run". A helper process matches `MediaExtractionJob`/`TorrentJob`, but the global speed limit and the single network identity favour in-process. Because the C ABI and the CLI speak the same JSON, moving to a helper later is a transport change, not a redesign.

### 4.2 Shape

New crate `engine/macget-ffi` (`crate-type = ["staticlib"]`), about 150 lines:

```c
// engine/macget-ffi/include/macget_engine.h
typedef void (*mg_event_cb)(void *ctx, const char *json);   // called on a Rust thread
const char *mg_version(void);                                // "proto=1 core=0.2.0"
uint64_t mg_start(const char *spec_json, mg_event_cb cb, void *ctx);  // 0 = spec rejected
int32_t  mg_command(uint64_t session, const char *command_json);
void     mg_set_rate_limit(uint64_t bytes_per_sec);          // 0 = unlimited, process-wide
void     mg_set_log(mg_event_cb cb, void *ctx);
```

- One lazily created tokio runtime for the process (cap worker threads, e.g. 4).
- Every entry point is wrapped in `catch_unwind`; the session task's panic becomes a `failed {kind: "internal"}` event. Keep `panic = "unwind"` in the release profile.
- The callback receives a UTF-8 JSON string valid only for the call. The last event of every session is terminal (`done`, `stopped` or `failed`), after which the callback is never called again and Swift releases `ctx`.

Session state machine and messages (`proto` version 1):

```
start(spec)            -> probing
  event probed {total, ranges, etag, last_modified, content_disposition, content_type, final_url}
command begin {partial_path, pieces?, initial_cap}     (Swift has done filename, disk and host-cap work)
  event progress {bytes, pieces[{id,start,end,written,active}], workers, cap, limited_by, protocol, links[]}   every 250 ms
  event cap_learned {cap, reason: demoted|throttled}
  event stalled                (after 3 restarts; session then stops and emits stopped)
command set_connections {n} | set_links {links[]} | cancel
  terminal: done {bytes}  |  stopped {pieces}  |  failed {kind, message, http_status?, pieces}
```

`spec` carries: url, headers, user agent, credential (Basic), connections, max attempts, idle timeout, links, and for a resume the known `total`/`etag`/`last_modified` so the probe is skipped (as Swift does today). `failed.kind` is one of `auth_required`, `http_status`, `validator_changed`, `wrong_content_range`, `tls_certificate`, `bad_url`, `disk`, `truncated`, `attempts_exhausted`, `unsupported`, `internal`. PR 3 added `network` (name resolution failed, or the probe got no answer): the app should treat it like Swift's retryable errors, not as a reason to fall back. PR 4 added `partial_mismatch` (the resume table or the partial file doesn't fit): start over without the partial, as for `validator_changed`. PR 5 added `tls_certificate`, as planned. Basic is sent up front only over https; over http only after the home origin answers 401 with a Basic challenge, as URLSession does. PR 6 added `truncated` as planned. `progress.limited_by` is `user_setting`, `learned_host_cap`, `demoted` or `throttled` (Swift's `ThreadLimitReason` plus the 429 cap). `set_connections` is honoured before `begin` too. The speed limit is `macget_core::rate::set_rate_limit`, one bucket per process, and `Retry-After` is capped at 120 s like Swift. PR 7: addresses race 250 ms apart (`net::connect_any`); a stall restart looks the host up again; one `pwrite` over 20 ms moves that session's writes to `spawn_blocking`.

Secrets (Cookie, Authorization, password) cross only in the in-memory spec. Rust must never log header values.

### 4.3 Swift side

- `protocol HTTPDownloadJob: Actor` with what `DownloadEngine` calls on a coordinator today: `start`, `pause`, `cancelAndDiscard`, `suspend`, `adjustThreadCount`, `updateBonding`, `inspectionSnapshot`, `diagnosticsReport`, `currentDownload`. `DownloadCoordinator` conforms unchanged.
- `RustEngineBridge` (thin): Codable message types, `mg_start` wrapper that turns the callback into an `AsyncStream<RustEvent>`.
- `RustDownloadJob` (actor): the twin of `DownloadCoordinator` for the Rust path. It holds the `Download`, applies the `probed` event (filename, extension, sizes), runs the disk preflight, reads `HostCapStore`, sends `begin`, turns `progress` into `Download.chunks` + `DownloadSnapshot` via the existing `SpeedMeter`, runs the periodic disk check, and on `done` runs the existing finalize code. The finalize, restart-from-scratch and park logic should be lifted out of `DownloadCoordinator` into shared helpers rather than copied.
- `EngineRouter.choose(download:settings:links:systemProxyActive:) -> .swift | .rust` is pure and unit-tested.
- Fallback: on `failed` with kind `internal` or `unsupported` (and on `probed` with `total == nil`, or a non-Basic 401), `DownloadEngine` starts a `DownloadCoordinator` for the same `Download` with its current `chunks`. At most once per download per run; logged with the reason. Other failure kinds are real failures and behave as today.
- Because both engines read and write the same `chunks` and the same partial, a download paused under one engine can resume under the other. Parity tests must cover that in both directions.

### 4.4 Building

- `scripts/build-engine.sh`: finds cargo (PATH, `~/.cargo/bin`, then the rustup toolchain directory the way `engine/bench/run.sh` already does; on this machine cargo is not on PATH), runs `cargo build --release -p macget-ffi --locked` for each arch in `$ARCHS`, `lipo`s if more than one, writes `engine/target/xcode/libmacget_ffi.a`. Fails with a one-line install hint if cargo is missing.
- Xcode: a "Build Rust engine" run-script phase before Compile Sources calling that script; `OTHER_LDFLAGS` gets the `.a`; `SWIFT_OBJC_BRIDGING_HEADER` points at the header. Always build the Rust side in release profile, even for Debug app builds; a no-op cargo run is about a second.
- **Script sandboxing (unverified):** the project sets `ENABLE_USER_SCRIPT_SANDBOXING = YES`. cargo reads all of `engine/**` and writes `engine/target`, which a sandboxed phase cannot declare file by file. Expect to set it to `NO` on the app target. If that is unwelcome, the fallback is building the library outside Xcode (script run by CI, `release.sh` and developers) and linking a prebuilt file.
- **Architectures (unverified):** `project.pbxproj` has no `ARCHS` override and `ONLY_ACTIVE_ARCH = YES` only in Debug, so a Release build is probably universal (the capture-host phase loops over `$ARCHS`, and `Vendor/bin/ffmpeg` is a fat binary). The appcast and cask both declare arm64 only. Either set Release `ARCHS = arm64`, or install the `x86_64-apple-darwin` Rust target and build both slices. Check with `lipo -archs` on the 1.7.0 app first.
- Deployment target: export `MACOSX_DEPLOYMENT_TARGET` to cargo so the objects match 26.4 and the linker stays quiet.
- Signing: a static library is part of the main executable. No new nested code, no entitlement change, nothing new for hardened runtime or a later notarization.
- SwiftUI previews: the existing phases skip when `ENABLE_PREVIEWS = YES`; the Rust phase must not skip (the link needs the library) but can reuse an existing build.
- CI (`.github/workflows/ci.yml`, `macos-26`): add a Rust toolchain step and `Swatinem/rust-cache` with `workspaces: engine` before the build. GitHub's macOS images ship rustup **(assumed)**. `engine.yml` keeps running on `engine/**` changes only.
- `scripts/release.sh`: no structural change, since the build phase does the work. Add a preflight that `scripts/build-engine.sh --check` finds cargo, and print `mg_version()` output in the release log.

## 5. Parity testing

The benchmark already runs both engines against `bench-server` and checks SHA-256. Parity tests reuse that server for correctness, not speed.

- `MacgetTests/EngineParityTests.swift`, env-gated like `EngineBenchmarkTests` (`TEST_RUNNER_MACGET_PARITY_SERVER=<path to bench-server>`). Each scenario starts a fresh server and runs once per engine through the `HTTPDownloadJob` protocol, then asserts the same things for both: final status, SHA-256, final filename, that `chunks` collapsed, and scenario-specific facts.
- Scenarios, added alongside the feature that needs them. `bench-server` today has rate-per-connection, latency, one slow connection, `no_head`, and `max_conns` with reject or silent. New knobs needed: redirect chain (same and cross origin), `Set-Cookie` on redirect, Basic auth, ETag change after N requests, no `Accept-Ranges`, no `Content-Length`, 429 with `Retry-After`, drop connection after N bytes, `Content-Disposition`.
- Cross-engine scenarios: start on Swift, pause at about 40%, resume on Rust, and the reverse; kill the Rust session without `stopped` (simulated crash) and resume on Swift.
- A CI job in `ci.yml` builds `bench-server` and runs the parity class. Keep sizes small (tens of MB) so it stays under a few minutes.
- Protocol fixtures: `engine/macget-ffi/tests/fixtures/*.json`, decoded by a Rust test and by a Swift test, so a field rename breaks both builds.

## 6. Phased migration

One PR at a time: PR, merge, pull main, next. Until PR 17 the Swift engine is the default and nothing a user does changes unless they turn the toggle on. Effort is focused working days.

### Phase 0: seams (app only, no behaviour change)

**PR 1. `HTTPDownloadJob` protocol.** (0.5 to 1 d)
- Scope: new `Macget/Engine/HTTPDownloadJob.swift`; `DownloadCoordinator` conforms; `DownloadEngine.coordinators` becomes `[UUID: any HTTPDownloadJob]`.
- Tests: existing suite.
- Done: no diff in behaviour; `DownloadEngine` no longer names `DownloadCoordinator` outside `startCoordinator`.

**PR 2. Parity harness on the Swift engine.** (1 to 2 d)
- Scope: `EngineParityTests.swift` with the scenarios `bench-server` supports today (plain, `no_head`, slow connection, `max_conns` reject and silent, pause and resume); CI job.
- Done: green on CI with the Swift engine alone; the harness takes an engine parameter.

### Phase 1: make `macget-core` an engine, not a function (`engine/` only)

**PR 3. Session API, events, cancel, typed failures.** (2 to 3 d)
- Scope: `engine.rs` split into `Session` (commands in, events out) with the state machine of section 4.2; `download()` kept as a thin wrapper so `macget-rs` and the benchmark are unchanged; `FailureKind`; in-process park loop replaced by a `stalled` event; no rename at the end when a partial path is given; no header values in debug output.
- Tests: existing eight integration tests; new ones for cancel mid-download (`stopped` pieces sum equals file bytes written), stall emits `stalled`.
- Done: benchmark smoke run (`bench/run.sh --runs 1 --scenarios a --scale 0.05`) matches before.

**PR 4. Resume and validators.** (1 to 2 d)
- Scope: `begin` with a piece table; open without truncate; length check; `If-Range` from Last-Modified; `validator_changed`; probe reads `Last-Modified`, `Content-Disposition`, `Content-Type`.
- Tests: cancel at 50%, restart from the returned pieces, SHA matches; ETag change gives `validator_changed`; wrong-size partial is refused. New `bench-server` knob: ETag change.
- Done: a resumed download re-fetches no completed piece (assert on server-side byte count).

**PR 5. Redirects, headers, credentials, cookies.** (2 to 3 d)
- Scope: redirect resolution in the probe and on worker requests, cross-origin stripping, https downgrade refusal, re-resolve once on 401/403/404; request headers and user agent from the spec; Basic auth; per-download cookie jar; `auth_required` and `tls_certificate` kinds.
- Tests: new `bench-server` knobs (redirect, cookie-on-redirect, Basic auth); assert `Authorization` is not sent cross-origin.

**PR 6. Controls and limits.** (2 d)
- Scope: `set_connections`; process-wide rate limiter; `initial_cap` and `cap_learned`; `limited_by`; `Retry-After` HTTP-date and one cap; `disk` failure kind; truncation check for no-Range; unknown size reported as `unsupported`.
- Tests: rate limit holds within 10% over 10 s with 2 sessions; 429 knob; live connection change.

**PR 7. Connect robustness and write path.** (1 to 2 d)
- Scope: per-address connect timeout with staggered fallback; re-resolve on stall restart; measure `pwrite` latency and move writes to `spawn_blocking` when a write exceeds a threshold (R4).
- Tests: first address blackholed (bind a listener that never accepts) still connects; a slow-disk simulation does not delay the 250 ms tick.

### Phase 2: the bridge

**PR 8. `macget-ffi` crate and JSONL CLI.** (2 d)
- Scope: `engine/macget-ffi` (C ABI, runtime, `catch_unwind`, log callback, header); `macget-rs run --jsonl` speaking the same protocol on stdin/stdout; fixtures.
- Tests: a Rust test that calls the C functions through `extern "C"` and completes a download; forced panic yields `failed {internal}`; fixtures round-trip.
- Done: `engine.yml` builds the staticlib.

**PR 9. Link it into the app.** (1 to 2 d, the riskiest build change)
- Scope: `scripts/build-engine.sh`; Xcode phase, linker flag, bridging header; `Macget/Engine/Rust/RustEngineBridge.swift` (Codable messages, event stream); CI toolchain and cache; `SETUP.md` note; resolve the sandboxing and architecture questions.
- Tests: `mg_version()` smoke test; Swift decoding of the shared fixtures.
- Decided in PR 9: contributors need rustup (Q2). Release is arm64-only (Q3); the shipped 1.7.0 binary already was. Script sandboxing is off for the app target. The library is linked as a file in the Frameworks phase, not through `OTHER_LDFLAGS`, so that Rust-only changes relink the app.
- Done: Debug build, `xcodebuild test`, and `./scripts/release.sh --no-notarize` all succeed on a clean checkout; DMG size delta recorded in the PR. App behaviour unchanged (nothing calls `mg_start` yet).

### Phase 3: the Rust path behind a hidden flag

**PR 10. `RustDownloadJob` and `EngineRouter`.** (3 d)
- Scope: the adapter of section 4.3 for the plain path (probe, checks, begin, progress, finalize, pause, cancel, suspend); shared finalize helpers extracted from `DownloadCoordinator`; router that returns `.rust` only when the hidden default `MacgetHTTPEngine = rust` is set and no proxy applies, bonding is not active, and the download is `.httpFile`.
- Tests: router table tests; adapter tests against a fake bridge (scripted events) for every state transition, including shutdown suspend.
- Done: with the flag set, a real download completes, pauses, resumes across relaunch, and cancels cleanly.

**PR 11. Failure handling and automatic fallback.** (2 d)
- Scope: `auth_required` prompts through the existing handler; `validator_changed` restart-once; `stalled` parks and uses `scheduleStallRetry`; `disk` pauses; `cap_learned` writes `HostCapStore`; fallback to `DownloadCoordinator` on `internal`, `unsupported`, unknown size, non-Basic 401.
- Tests: fake-bridge tests per failure kind; fallback keeps progress (no re-download of finished pieces).

**PR 12. Parity suite on both engines; benchmark through the app path.** (1 to 2 d)
- Scope: run every parity scenario for both engines and the cross-engine ones; `EngineBenchmarkTests` gains `MACGET_BENCH_ENGINE=rust` so the benchmark measures the linked path, not just the CLI.
- Done: parity green in CI; one full benchmark run recorded in `engine/bench/results/` showing the in-app Rust path within about 5% of the CLI.

**PR 13. Inspector, diagnostics, local stats.** (1 to 2 d)
- Scope: `DownloadInspection` and `DownloadDiagnostics` from Rust progress (new limit reasons need plain-language copy in the pure copy types and their tests); engine name and protocol in the diagnostics report; append one line per finished or failed HTTP download to `~/Library/Application Support/Macget/engine-stats.jsonl` (engine, bytes, seconds, protocol, retries, fallback reason, failure kind; no URLs or hostnames).
- Done: Details panel shows the same things for both engines.

### Phase 4: beta in a release

**PR 14. Visible toggle and 1.8.0.** (1 d plus the release)
- Scope: `AppSettings.httpEngineOverride: HTTPEngineChoice?` (nil means "app default", which is Swift in 1.8); Settings ▸ Network switch "Try the new download engine (beta)"; changelog. Storing an optional override, not a concrete value, is what lets 1.9 change the default for everyone who never touched it.
- Done: release 1.8.0 per section 7.

### Phase 5: close the routed gaps, then flip

**PR 15. Proxy support.** (2 to 3 d)
- Scope: HTTP CONNECT for https and absolute-form for http through a proxy passed in the spec; Swift resolves app proxy, else system proxy for the URL (including PAC through CFNetwork); 407 maps to `auth_required`; router stops excluding proxied downloads. SOCKS: route to Swift or drop (decision).
- Tests: a small CONNECT proxy in `bench-server`.

**PR 16. Bonding.** (3 to 4 d plus a hardware session)
- Scope: `set_links`, link strikes and rejection, re-admission, per-link connections and status, demotion on the default link's own throughput; adapter feeds `LinkStatBuilder`; router stops excluding bonded downloads.
- Tests: `BondingCoordinatorTests` equivalents against a fake bridge; Rust tests with two loopback aliases where possible; manual Wi-Fi + iPhone run, recorded as benchmark scenario e.
- As built: the default link stays unpinned (a pinned one would bypass a VPN), unlike the POC. `links` replaces `bond` in the spec. The Wi-Fi + iPhone run is still to do.

**PR 17. Unknown-size streams, then default flip (1.9.0).** (1 to 2 d)
- Split in two PRs: unknown sizes first, then the default.
- Scope: unbounded single stream in Rust; app default becomes Rust; the toggle becomes "Use the classic download engine". Fallback stays.
- Done: section 7 flip criteria met.

### Phase 6: removal (2.0.0)

**PR 18a/18b. Delete the Swift HTTP engine.** (2 d)
- Scope: remove `DownloadCoordinator`, `ChunkWorker`, `FileWriter`, `ChunkPlanner`, `ChunkSplitter`, `SlotFiller`, `DemotionPolicy`, `RangeResponseValidator`, `RateLimiter`, `NWPinnedTransport`, `HTTPResponseParser`, `PinnedTransport` and their tests; the router and toggle; the Swift column of the benchmark. Keep `RangeProbe` (UI), `URLSessionFactory.metadata`, `HostCapStore`, `SpeedMeter`, `NetworkLinkMonitor`, `LinkStat*`, `BondingSettings`, `FilenameResolver`, `DiskSpaceChecker`, `ChecksumVerifier`.
- Precondition: decisions on Digest/NTLM, SOCKS and HTTP/3 are made, because after this there is nothing to route to.
- Update `CLAUDE.md` and `docs/architecture.md` in the same PR.

Totals: Phase 0 about 2 d, Phase 1 about 10 d, Phase 2 about 4 d, Phase 3 about 8 d, Phase 4 about 1 d, Phase 5 about 8 d, Phase 6 about 2 d.

## 7. Release plan

**Channel.** Keep the single Sparkle feed at `https://macget.suryansh.work/appcast.xml`. A beta channel would need an updater delegate (`UpdaterController` passes `updaterDelegate: nil` today), channel-tagged appcast items, and a check that the `macget-site` Worker passes them through. A runtime toggle gives the same opt-in with none of that, and lets a user switch back without reinstalling.

**Versions.**

| Version | Contents | Default engine |
|---|---|---|
| 1.7.x | Phases 0 to 3 can ship here invisibly as they merge, if a bug-fix release is needed meanwhile. Rust is linked from PR 9 but unreachable without the hidden default | Swift |
| 1.8.0 | Visible beta toggle (PR 14) | Swift |
| 1.8.x | Fixes from dogfooding; proxy and bonding support as they land | Swift |
| 1.9.0 | Default flip (PR 17). Classic engine still selectable; automatic fallback on | Rust |
| 2.0.0 | Swift HTTP engine removed (PR 18) | Rust only |

**Dogfood criteria for the flip** (owner's own use plus any volunteers, at least two weeks on 1.8.x):
1. At least 200 completed HTTP downloads on Rust in `engine-stats.jsonl` across at least 20 hosts, including some multi-GB files and at least one each of: redirected, cookie-captured from the browser, Basic auth, resumed after relaunch, paused by Wi-Fi loss.
2. Zero corrupt files: every Rust download with an expected checksum passes, and a spot check of others against a `curl` copy matches.
3. Automatic fallbacks with kind `internal`: zero. Fallbacks with kind `unsupported`: each one explained by a known routed gap.
4. No hang at quit (the `stopped` event always arrives within 2 s).
5. A full benchmark run where Rust is not slower than Swift by more than 10% in any scenario. Scenario c is the one to watch (892 vs 983 MB/s on 2026-12-22).

**Deciding without telemetry.** The app has no analytics and this plan adds none. Evidence comes from the local stats file, the diagnostics report (which will name the engine), the parity suite, the benchmark, and GitHub issues. The issue template should ask for the engine line from "Copy diagnostics".

**Rollback.**
- Per user: turn the toggle off. Downloads in progress continue on the other engine from the same pieces.
- Per download: the automatic fallback.
- Per release: ship a point release that changes the default back. The override field means users who explicitly chose Rust keep it. Sparkle cannot downgrade, so rollback is always a new build; keep the Swift engine in the tree until 2.0.0 for that reason.
- After 2.0.0 there is no rollback short of reverting PR 18. Do not cut 2.0.0 until 1.9.x has been out for a few weeks with no engine-attributed issues.

**Homebrew cask.** No change to `scripts/macget.cask.tmpl`: same asset name, same arm64 and Tahoe requirements, no new dependency (the library is inside the app binary). `publish-cask.sh` is unaffected.

**DMG size.** The 1.7.0 DMG is 140,009,312 bytes, nearly all of it the bundled ffmpeg, ffprobe and yt-dlp. A release static build of hyper + rustls + ring + tokio typically adds 2 to 4 MB to the executable **(estimate; no release build existed in `engine/target` to measure)**. PR 9 records the real delta. `debug = 1` in the workspace release profile adds line tables to the archive; confirm the Xcode Release strip removes them or set `strip = "debuginfo"` for the ffi crate.

**Later notarization.** Nothing in this design adds nested executables or dylibs, so the notarization path in `release.sh` is unchanged.

## 8. Risks, ranked

| # | Risk | Why it matters | Mitigation |
|---|---|---|---|
| R1 | Silent data corruption on resume or cross-engine handoff | The one failure users cannot see. Rust reports `written` only after `pwrite`, but an aborted worker, a split, and a coalesce all rewrite piece boundaries | Parity tests assert SHA-256 on every scenario including cancel-at-random-offset loops; the adapter rejects any piece table whose spans do not tile `[0, total)`; keep Swift's "partial must be full size" check |
| R2 | Xcode build integration breaks contributors or the release build | The project promises "open and press Run"; script sandboxing and the universal-binary question are both unverified | PR 9 is isolated and changes no behaviour; `build-engine.sh` gives a clear error; decide arm64-only Release explicitly; consider prebuilt libraries after the engine repo split |
| R3 | Behaviour differences on hosts not in the benchmark | Evidence covers two internet hosts. The ramp, the 429 cap and HTTP/2 multiplexing could each be worse somewhere (curl and aria2 beat both engines on OVH) | Beta period on real hosts; `engine-stats.jsonl`; keep the toggle through 1.9; `h2_conns` stays configurable |
| R4 | Blocking `pwrite` on runtime threads | With 16 workers on a slow volume (SMB share, external HDD) the runtime threads block and the watchdog and timeouts stall with them | PR 7: measure, move slow writes to `spawn_blocking`; add a slow-disk test |
| R5 | A Rust abort (not a panic) kills the app | `catch_unwind` does not cover aborts, stack overflow or bugs in `unsafe` libc calls | Keep `unsafe` to the existing three call sites; run the engine tests under the address sanitizer once in CI; helper-process transport remains possible on the same protocol |
| R6 | Proxy bypass | Rust connects directly; routing a proxied download to it would leak traffic outside a corporate or privacy proxy | Router excludes any download with an app or system proxy until PR 15; router test pins this |
| R7 | Credentials and cookies leak across origins or into logs | New redirect code handles `Authorization` and `Cookie` | Stripping rules copied from the pinned path, tested with the server asserting what it received; no header values in logs |
| R8 | Two engines to maintain for months | Every engine bug fix may need doing twice | Freeze feature work on the Swift HTTP engine once PR 10 lands; fixes only |
| R9 | TLS differences | rustls has no TLS 1.0/1.1, no client certificates, and reports certificate errors differently; user-installed roots should work through the platform verifier **(assumed)** | Test against a host with a private root installed; route `tls_certificate` failures to a clear message, not to Swift |
| R10 | Shutdown ordering | `applicationShouldTerminate` waits on `suspendAllForShutdown`; a session that never emits `stopped` would hang quit | Timeout in the adapter (2 s) after which state from the last progress event is persisted |

## 9. Open questions for the owner, ranked

1. **Boundary:** accept in-process static library with C ABI + JSON, or prefer a helper process for crash isolation at the cost of a second network identity and a daemon for the speed limit?
2. **Rust toolchain for contributors:** require rustup to build the app (simple, recommended until the split), or keep "open and Run" by committing or downloading a prebuilt library?
3. **Release architecture:** make Release arm64-only in the project (matches the appcast and cask), or build a universal Rust library?
4. **Auth scope:** port Digest? Drop NTLM? Until decided, those route to Swift, which blocks 2.0.0.
5. **Beta surface:** visible Settings toggle (recommended) or hidden default only for 1.8.0?
6. **429-learned caps:** should a cap learned from throttling be written to `HostCapStore` (7 days), or stay per-download as in Rust today?
7. **HTTP/3:** accept losing URLSession's HTTP/3 attempt with the Swift engine's removal?
8. **Proxy scope:** HTTP CONNECT only, or SOCKS as well? PAC support required?
9. **Version naming:** is engine removal worth calling 2.0.0, or just 1.10.0?
10. **Request-timeout setting:** map to Rust's body-idle timeout, or retire the setting?

## 10. Repository split

`engine/README.md` already states the rule that makes a split possible: the app uses only `macget-core`'s public API, and engine changes stay under `engine/`.

- **Not before Phase 3 is done.** Through PR 13 nearly every step changes the protocol and the adapter together. In a one-PR-at-a-time workflow a second repo turns each of those into two PRs plus a version bump.
- **Awkward before Phase 6.** `engine/bench` runs `xcodebuild` against `MacgetTests/EngineBenchmarkTests` for the Swift column and for the in-app Rust path. Split earlier and the harness either stays behind in the app repo or loses those columns.
- **Sensible point: after 1.9.0 has settled, ideally together with or just after PR 18.** By then `proto` is stable, the Swift column is gone, and the engine can release on its own cadence. Do `git subtree split --prefix=engine` into `threestreams/<engine-repo>`, have that repo's CI publish a signed `libmacget_ffi.a` (or XCFramework) per tag, and have `scripts/build-engine.sh` download the pinned tag instead of invoking cargo. That also answers open question 2 for good: app contributors no longer need Rust.
- The appcast concern noted for moving the app repo does not apply here; the engine repo has no update feed.
- If the split never happens, nothing in this plan is lost. It is optional.

## 11. Verified versus assumed

Verified by reading the code: everything in section 2; the Swift behaviours cited with file and line in section 3; build settings quoted in 4.4; `bench-server` knobs; appcast and cask contents; absence of analytics code; cargo not on PATH on this machine with a rustup stable toolchain present.

Assumed or unverified: URLSession's implicit cookie and system-proxy behaviour for this session configuration; that the Release app is currently universal; that script sandboxing blocks a cargo phase; that GitHub's `macos-26` image has rustup; the DMG size delta; that the platform verifier honours user-installed roots. Nothing was built or run for this plan.
