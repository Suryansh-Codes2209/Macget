//! End-to-end tests against the in-process bench server.

use std::sync::Arc;
use std::time::{Duration, Instant};

use bench_server::{hex, OverLimit, ServerConfig};
use macget_core::engine::{download, Options};
use macget_core::net::{connect_tcp, Link};
use sha2::{Digest, Sha256};

async fn start(cfg: ServerConfig) -> std::net::SocketAddr {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(bench_server::serve(listener, Arc::new(cfg)));
    addr
}

fn tmp(name: &str) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!("macget-core-test-{}-{}", std::process::id(), name));
    std::fs::create_dir_all(&dir).unwrap();
    dir.join("out.bin")
}

fn sha_file(p: &std::path::Path) -> String {
    hex(&Sha256::digest(std::fs::read(p).unwrap()))
}

#[tokio::test(flavor = "multi_thread")]
async fn downloads_exact_bytes_with_many_workers() {
    let addr = start(ServerConfig::default()).await;
    let size = 64 * 1024 * 1024 + 12_345;
    let out = tmp("basic");
    let mut o = Options::new(format!("http://{addr}/gen/{size}.bin"), &out);
    o.connections = 8;
    o.stagger = Duration::from_millis(1);
    let r = download(o).await.unwrap();
    assert!(r.supports_range);
    assert_eq!(r.bytes, size);
    assert_eq!(r.pieces_planned, 8); // 64 MiB / 8 MiB target, >= threads
    assert_eq!(sha_file(&out), bench_server::sha256_hex(size));
    assert!(!out.with_file_name(".out.bin.macget-partial").exists());
}

#[tokio::test(flavor = "multi_thread")]
async fn probe_falls_back_to_ranged_get_when_head_is_refused() {
    let addr = start(ServerConfig { no_head: true, ..Default::default() }).await;
    let size = 3 * 1024 * 1024 + 7;
    let out = tmp("nohead");
    let mut o = Options::new(format!("http://{addr}/gen/{size}.bin"), &out);
    o.connections = 4;
    let r = download(o).await.unwrap();
    assert!(r.supports_range);
    assert_eq!(sha_file(&out), bench_server::sha256_hex(size));
}

#[tokio::test(flavor = "multi_thread")]
async fn endgame_split_rescues_a_slow_connection() {
    // Connection #2 is throttled to 64 KiB/s: its 8 MiB piece alone would take
    // ~2 minutes. Splitting must hand the bulk of it to fast connections.
    let addr = start(ServerConfig { slow_conn: Some(2), slow_rate: 64 * 1024, ..Default::default() }).await;
    let size = 48 * 1024 * 1024;
    let out = tmp("slow");
    let mut o = Options::new(format!("http://{addr}/gen/{size}.bin"), &out);
    o.connections = 4;
    o.stagger = Duration::from_millis(1);
    let t = Instant::now();
    let r = download(o).await.unwrap();
    assert!(r.splits > 0, "expected endgame splits");
    assert!(t.elapsed() < Duration::from_secs(40), "tail not rescued: {:?}", t.elapsed());
    assert_eq!(sha_file(&out), bench_server::sha256_hex(size));
}

#[tokio::test(flavor = "multi_thread")]
async fn slow_connections_show_progress_before_the_write_buffer_fills() {
    // 256 KiB/s per connection fills a 1 MiB buffer in 4 s, longer than the
    // 2 s stall timeout. Progress must still be visible (and survive the
    // watchdog), or every restart discards the buffers and the download fails.
    let addr = start(ServerConfig { rate_per_conn: Some(256 * 1024), ..Default::default() }).await;
    let size = 4 * 1024 * 1024;
    let out = tmp("slowbuf");
    let mut o = Options::new(format!("http://{addr}/gen/{size}.bin"), &out);
    o.connections = 4;
    o.stagger = Duration::from_millis(1);
    o.write_buf = 1 << 20;
    o.stall_timeout = Duration::from_secs(2);
    let r = download(o).await.expect("download must not stall");
    assert_eq!(r.bytes, size);
    assert_eq!(sha_file(&out), bench_server::sha256_hex(size));
}

#[tokio::test(flavor = "multi_thread")]
async fn ip_bound_if_pins_the_socket_to_the_named_interface() {
    let addr = start(ServerConfig::default()).await;
    let lo0 = Link::named("lo0").unwrap();
    let s = connect_tcp(addr, &lo0).await.expect("loopback reachable over lo0");
    let bound = socket2::SockRef::from(&s).device_index_v4().unwrap();
    assert_eq!(bound, lo0.ifindex);
    // The default route leaves the option unset.
    let s = connect_tcp(addr, &Link::default_route()).await.unwrap();
    assert_eq!(socket2::SockRef::from(&s).device_index_v4().unwrap(), None);
    assert!(Link::named("definitely-not-an-if0").is_err());
}

/// proof.ovh.net-style limit: 4 connections, the rest answered 429.
#[tokio::test(flavor = "multi_thread")]
async fn throttled_host_drops_to_its_connection_limit() {
    let cfg = ServerConfig { max_conns: Some(4), rate_per_conn: Some(4 << 20), ..Default::default() };
    let addr = start(cfg).await;
    let size = 48 * 1024 * 1024 + 3;
    let out = tmp("limit429");
    let mut o = Options::new(format!("http://{addr}/gen/{size}.bin"), &out);
    o.connections = 16;
    o.stagger = Duration::from_millis(10);
    let t = Instant::now();
    let r = download(o).await.unwrap();
    assert_eq!(sha_file(&out), bench_server::sha256_hex(size));
    assert!(r.throttled > 0, "the server must have answered 429");
    assert!(r.final_workers <= 4, "cap should fall to the limit, got {}", r.final_workers);
    assert!(r.pieces_final < r.pieces_planned, "unstarted pieces should be merged once throttled");
    // The ramp (2 → 4 → 8) meets the limit at 8, so most connections never ask.
    assert!(r.throttled <= 8, "ramp should avoid a burst of 429s, got {}", r.throttled);
    // 48 MiB at 4 x 4 MiB/s is 3 s; without the cap the 429s retry for much longer.
    assert!(t.elapsed() < Duration::from_secs(15), "took {:?}", t.elapsed());
}

/// Connections over the limit are accepted and never answered.
#[tokio::test(flavor = "multi_thread")]
async fn silent_connections_time_out_instead_of_hanging() {
    let cfg = ServerConfig { max_conns: Some(4), over_limit: OverLimit::Silent, rate_per_conn: Some(4 << 20), ..Default::default() };
    let addr = start(cfg).await;
    let size = 48 * 1024 * 1024 + 3;
    let out = tmp("limitsilent");
    let mut o = Options::new(format!("http://{addr}/gen/{size}.bin"), &out);
    o.connections = 16;
    o.stagger = Duration::from_millis(10);
    o.header_timeout = Duration::from_secs(2);
    let t = Instant::now();
    let r = download(o).await.unwrap();
    assert_eq!(sha_file(&out), bench_server::sha256_hex(size));
    assert!(t.elapsed() < Duration::from_secs(30), "took {:?}", t.elapsed());
    assert!(r.retries > 0);
}

#[tokio::test(flavor = "multi_thread")]
async fn ramp_reaches_full_concurrency_on_a_willing_host() {
    let addr = start(ServerConfig { rate_per_conn: Some(2 << 20), ..Default::default() }).await;
    let size = 160 * 1024 * 1024;
    let out = tmp("ramp");
    let mut o = Options::new(format!("http://{addr}/gen/{size}.bin"), &out);
    o.connections = 16;
    o.stagger = Duration::from_millis(10);
    let t = Instant::now();
    let r = download(o).await.unwrap();
    assert_eq!(r.final_workers, 16);
    // 160 MiB at 16 x 2 MiB/s is 5 s; stuck at 2 workers it would be 40 s.
    assert!(t.elapsed() < Duration::from_secs(9), "took {:?}", t.elapsed());
}
