# engine

MacGet's Rust download engine. **Not wired into the app yet.** The app still
uses the Swift engine in `Macget/`; this is where the replacement is built and
measured.

| Crate | What it is |
|---|---|
| `macget-core` | The engine, driven as a `session::Session` (headers, Basic auth, cookies and redirect rules in `request`) (commands in, events out; `engine::download` is the one-shot wrapper): range planning, piece splitting, HTTP/1.1 + HTTP/2 (ALPN), 429/503 throttling, timeouts, connection ramp |
| `macget-rs` | A CLI over `macget-core`, used by the benchmark |
| `bench-server` | A local HTTP server with Range, rate-limit, latency, slow-connection and connection-limit knobs |
| `bench/` | Benchmark harness comparing Swift, Rust, curl and aria2, plus past results |

```bash
cargo test --release          # from engine/
bench/run.sh --runs 1 --scenarios a --scale 0.05   # quick benchmark smoke test
```

See [`bench/README.md`](bench/README.md) for the scenarios and how to read the results.

**Boundary:** the Swift app must only use this through `macget-core`'s public
API (and, later, its Swift bindings). Keep engine changes inside `engine/` so it
can be split into its own repository with `git subtree split --prefix=engine`
once the API settles.
