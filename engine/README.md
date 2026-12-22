# engine

MacGet's Rust download engine. **Not wired into the app yet.** The app still
uses the Swift engine in `Macget/`; this is where the replacement is built and
measured.

| Crate | What it is |
|---|---|
| `macget-core` | The engine. A `session::Session` takes commands and emits events; `engine::download` is the one-shot wrapper. Range planning, piece splitting, resume, redirects, Basic auth and cookies (`request`), HTTP/1.1 + HTTP/2 (ALPN), 429/503 throttling, timeouts, connection ramp, the shared speed limit (`rate`) |
| `macget-ffi` | The C ABI the app links (`include/macget.h`): JSON spec in, JSON commands and events. `wire` defines the messages; `fixtures/` holds golden copies for the Swift side |
| `macget-rs` | A CLI over `macget-core`, used by the benchmark; `run --jsonl` speaks the wire protocol on stdin/stdout |
| `bench-server` | A local HTTP server with Range, rate-limit, latency, slow-connection, connection-limit, redirect, cookie, Basic auth, ETag-change, stall and truncation knobs |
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
