//! End-to-end tests against the in-process bench server.

use std::sync::Arc;
use std::time::{Duration, Instant};

use bench_server::{hex, ServerConfig};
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
