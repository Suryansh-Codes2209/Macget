//! Proof-of-concept Rust download engine for MacGet. Not wired into the app.
//!
//! * [`plan`]: pure scheduling decisions ported from the Swift engine.
//! * [`net`]: interface-pinned TCP, rustls (system trust store), HTTP/1.1 or HTTP/2 by ALPN.
//! * [`request`]: headers, cookies and the cross-origin rules for them.
//! * `auth`: Basic and Digest sign-in, for servers and proxies.
//! * [`rate`]: the process-wide speed limit.
//! * [`session`]: one download as commands in, events out (the API the app drives).
//! * [`engine`]: the coordinator behind a session (probe, plan, worker pool, split), plus the one-shot [`engine::download`].
pub mod engine;
pub mod session;
pub mod net;
pub mod plan;
pub mod rate;
pub mod request;
mod auth;
mod routes;
