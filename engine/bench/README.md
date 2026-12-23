# Engine benchmark: Swift vs Rust POC vs curl vs aria2

A proof of concept for answering one question with numbers: would a Rust
download engine beat MacGet's Swift engine? The app can now run it behind a
hidden setting (see `CLAUDE.md`). The Rust engine lives in [`engine/`](..), and the Swift side is
the env-gated test `MacgetTests/EngineBenchmarkTests.swift`, which drives the
real `DownloadCoordinator` headlessly.

## Running it

```bash
engine/bench/run.sh                       # a–c x3 runs, d/e x1 (~45–60 min)
engine/bench/run.sh --runs 1 --scenarios a --scale 0.05   # smoke test
```

`run.sh` builds the Rust workspace in release mode and the Xcode test bundle
(`build-for-testing`), then hands off to `bench.py`. It needs Xcode, rustup's
stable toolchain (found at `~/.rustup/toolchains/stable-aarch64-apple-darwin`
when `cargo` isn't on `PATH`) and `aria2c`. Scratch files go to
`$MACGET_BENCH_WORK` (default `$TMPDIR/macget-bench`). Results are written to
`results/<date>.md` (median table) and `results/<date>.json` (every run).

Each download's SHA-256 is checked against the source. For loopback scenarios
the source is `bench-server sha256 <size>`. Public files publish no digest, so
for internet runs the first completed download is the reference and every
other run must match it (marked "cross-engine").

## Scenarios

| | What | Server |
|---|---|---|
| a | Loopback, unthrottled, 4 GiB, 16 connections | `bench-server serve` |
| b | Loopback, 5 MiB/s per connection, 16 connections, 1 GiB | `--rate-per-conn 5M` |
| c | Loopback, 40 ms latency, one slow connection, 1 GiB | `--latency-ms 40 --slow-conn 2 --slow-rate 256K` |
| d | Real internet over HTTPS | public speed-test files (see below) |
| e | Bonding across interfaces | only if ≥ 2 interfaces are up, else recorded as skipped |

A fresh `bench-server` is started for every single download, so "connection
#2" is always the second TCP connection that engine opens.

Scenario d downloads `--internet-urls` (comma-separated, one scenario
`d1`, `d2`, … each) `--internet-runs` times per engine (default 1). The
defaults are two 100 MB files, `sin-speed.hetzner.com/100MB.bin` and
`proof.ovh.net/files/100Mb.dat`. The brief asked for ~1 GB files, but from
India those ran at ~0.8 MB/s, which would take hours. Both servers support
Range. Hetzner gives an empty reply to HEAD, so Swift's `RangeProbe` and the
Rust probe both fall back to `GET Range: bytes=0-0`. curl and aria2 never
send HEAD, so the quirk doesn't affect them. Scenario e uses the first
internet URL.

`bench.py` rewrites the results files after every download, so a stopped run
keeps everything it finished.

## Engines

| Engine | Invocation |
|---|---|
| swift | `xcodebuild test-without-building -only-testing:MacgetTests/EngineBenchmarkTests` with `TEST_RUNNER_MACGET_BENCH_*` env. Uses `URLSessionFactory.makeSession()`, the session `DownloadEngine` builds from default settings. |
| rust-app | The same test with `MACGET_BENCH_ENGINE=rust`: `RustDownloadJob` and the engine linked into the app. Its CPU and RSS include the hosted app, like swift's. |
| rust | `macget-rs get <url> -o <path> -c 16 --json` |
| curl | `/usr/bin/curl -sS -f -o <path> <url>` (single connection) |
| aria2 | `aria2c -x16 -s16 --file-allocation=trunc …` (`trunc` = sparse, like the other engines; aria2's default `prealloc` would write zeros first) |

All engines use 16 connections except curl.

## What the Rust engine mirrors

`macget-core/src/plan.rs` ports the Swift decisions with their constants and
the cases from the Swift unit tests:

- `ChunkPlanner.plan`: 1–16 threads, 64 KiB floor, 8 MiB target pieces, at most 256 planned pieces.
- `SlotFiller` / `ChunkSplitter`: steal the next unassigned piece; otherwise cancel the worker on the piece with the most bytes remaining and run both halves on fresh connections (1 MiB split floor, at most 512 pieces).
- The 100 ms spawn stagger, with `chunkFinished` → `fillIdleSlots` filling up to the cap mid-stagger.
- Retries: 5 attempts per spawn, exponential backoff (1 s base, 30 s cap, 0.5–1.0 jitter), 25 total attempts per piece, attempt budget reset on progress. Non-retryable: 200-for-Range, wrong Content-Range, 401/403/404/407/410/451.
- `DemotionPolicy`: halve workers after 4 attempts that moved under 16 KiB within 10 s, only while ≥ 16 KiB/s still flows; cancel the least-progressed workers.
- Stall watchdog: 30 s without bytes restarts all workers, 3 times, then fails.
- `RangeProbe`: HEAD, then `GET Range: bytes=0-0`.
- `BondingPolicy.quotas` / `nextLink`: split the 1–16 thread budget across links, at least 2 slots per link, assign each new worker to the link with the most free slots.
- Finish: `fsync(2)` (what `FileHandle.synchronize()` does, not `F_FULLFSYNC`), then rename `.name.macget-partial` into place.

### Deliberate differences

- **Write path.** Rust buffers 1 MiB per worker and calls `pwrite` directly from each worker: no shared file offset, no lock. Swift buffers 64 KiB and serializes every write through the `FileWriter` actor (seek + write). `--write-buf-kb 64` gives Rust the Swift buffer size.
- **Protocol.** Rust offers `h2` and `http/1.1` in ALPN (`--http 1.1` turns h2 off). On HTTP/2 the workers are streams spread over up to `--h2-conns` connections (default 1, like URLSession); cancelling a worker resets only its stream, so splits cost no new handshake. HTTP/1.1 keeps one TCP connection per worker, like aria2. URLSession may also try HTTP/3, because the engine sets `assumesHTTP3Capable`; Rust has no HTTP/3. Loopback (plain `http://`) is HTTP/1.1 for both engines.
- **Throttled hosts.** A 429 or 503 lowers the worker cap to the number of workers currently reading a body, honours `Retry-After` (delta-seconds, capped at 5 min), and merges the unstarted pieces into one range per run, so the host sees a few long requests instead of one per 8 MiB. Some hosts limit how often you ask, not how many connections you have (proof.ovh.net takes ~4 requests, then answers `Retry-After: 10`), so the engine also saves requests before it is refused: one worker makes one request, each worker's first HTTP/2 request runs to the end of what nobody has started (`Coordinator::reach`) and can take over what others were refused, and a split on HTTP/2 or on a host that refused us shortens the running request instead of replacing it. `tests/request_limit.rs` covers this. Swift learns a cap per host instead (`HostCapStore`) and keeps 8 MiB pieces.
- **Ramp.** Rust starts at 2 workers and doubles (4, 8, 16) once the host has accepted that many: as many good response heads since the last step, or as many workers streaming at once (`--no-ramp` opens all at once). Either signal alone stalls: the instantaneous count with short pieces (scenario c stuck at 8), the response count with long slow ones. Growth is never judged on throughput, only stopped by a refusal, so it doesn't settle low on a saturated link the way Swift's removed upward probe did. It exists because 16 simultaneous requests to a per-IP-limited host draw a burst of 429s, after which proof.ovh.net went silent for minutes (two 625 s runs on 2026-12-21 before the ramp). The 100 ms stagger already spaced spawns over 1.5 s, so on a willing host the ramp costs about one round trip.
- **Timeouts.** Per attempt: 10 s to connect (TCP + TLS), 15 s for the response head, 20 s without body bytes. A timed-out or broken HTTP/2 connection is evicted from the pool, and the stall watchdog's restart forgets every pooled connection. Swift relies on the 30 s stall watchdog plus URLSession's own timeouts.
- **TLS.** rustls with the *ring* provider and `rustls-platform-verifier` (macOS trust store). Swift uses Secure Transport/Network.framework.
- **Bonding.** Both engines leave the default route's connections to the routing table and pin only the extra links: Rust with `IP_BOUND_IF` (socket2 `bind_device_by_index_v4/v6`), Swift with `NWConnection.requiredInterface`. (The results up to 2026-12-22 are from a build that pinned the default link too.) The binding is covered by `ip_bound_if_pins_the_socket_to_the_named_interface`, which reads the option back with `getsockopt`.
- **Out of POC scope.** No redirects, proxies, auth or cookies; no persistence or resume; no `HostCapStore`; no disk-space checks; no per-link speed meters or link-failure strikes; no UI snapshots (the Swift engine publishes them every 250 ms). Servers with no Range support or no size are handled minimally.

## Measurement caveats

- **Swift CPU and RSS come from the test process**, which is the hosted Macget app plus XCTest. CPU is a `getrusage` delta across the download, so it includes whatever the idle app does meanwhile: link probes every 30 s, the 1 Hz clipboard poll, and SwiftUI. `peak_rss_kb` is the *process* peak, so it includes the app's baseline (`baseline_rss_kb` in the JSON, about 130 MB). Compare Swift's RSS with care. Its wall time is measured inside the test (`coordinator.start()` → terminal state) and excludes app launch.
- **Rust** reports whole-process `getrusage` from the CLI. Wall time runs from DNS/probe to rename, so it includes `fsync`.
- **curl and aria2** are timed by `bench.py`: wall from spawn to reap, CPU and RSS from `wait4()`. That includes process startup, a few milliseconds. **Neither one fsyncs**, while Swift and Rust do. On the 4 GiB loopback run, that flush is a visible share of Swift's and Rust's wall time.
- **Latency is simulated server-side** as a 40 ms sleep before each response head. That models per-request time-to-first-byte, not a real RTT: TCP handshakes and congestion windows are unaffected. A real RTT needs `dnctl`/`pfctl`, which needs root.
- **The page cache is not dropped** between runs (`purge` needs root). `bench.py` runs `sync` and waits 2 s after each download, and it interleaves engines within each run (swift, rust, curl, aria2, then repeat) to spread any drift.
- **Loopback numbers measure engine overhead**, not network behaviour. The server, the client and the disk all share one machine.
- **Internet numbers** describe the link at the time they were taken. See the pre-flight note in the results file.
- **Per-IP limits matter more than the engine.** proof.ovh.net limits both
  concurrent requests (~3) and request *rate* per IP, even on one HTTP/2
  connection: extra requests get 429 with `Retry-After: 10`, and after a burst
  of them a connection can go silent. See `results/2026-12-08-d-rerun.md` and
  `results/2026-12-21-d.md`. `bench-server --max-conns N --over-limit reject|silent`
  reproduces the concurrency part on loopback.
