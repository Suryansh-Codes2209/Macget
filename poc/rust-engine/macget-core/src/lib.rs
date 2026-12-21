//! Proof-of-concept Rust download engine for MacGet. Not wired into the app.
//!
//! * [`plan`]: pure scheduling decisions ported from the Swift engine.
//! * [`net`]: interface-pinned TCP, rustls (system trust store), HTTP/1.1 or HTTP/2 by ALPN.
//! * [`engine`]: the coordinator (probe, plan, worker pool, split, finalize).
pub mod engine;
pub mod net;
pub mod plan;
