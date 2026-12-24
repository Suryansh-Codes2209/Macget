//! Live connection changes, limited_by, servers without Range or size.

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use bench_server::ServerConfig;
use macget_core::session::{Event, FailureKind, LimitedBy, Session, Spec};
use sha2::Digest;

async fn start(cfg: ServerConfig) -> std::net::SocketAddr {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(bench_server::serve(listener, Arc::new(cfg)));
    addr
}

fn partial(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("macget-limits-test-{}-{}", std::process::id(), name));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir.join(".out.bin.macget-partial")
}

fn spec(url: String) -> Spec {
    let mut s = Spec::new(url);
    s.stagger = Duration::from_millis(1);
    s
}

async fn next(s: &mut Session) -> Event {
    tokio::time::timeout(Duration::from_secs(60), s.next_event()).await.expect("event within 60 s").expect("an event")
}

#[tokio::test(flavor = "multi_thread")]
async fn connections_change_mid_download() {
    // Slow per connection so the download outlives the checks.
    let addr = start(ServerConfig { rate_per_conn: Some(1 << 20), ..Default::default() }).await;
    let path = partial("live");
    let mut sp = spec(format!("http://{addr}/gen/{}.bin", 256u64 << 20));
    sp.connections = 2;
    let mut s = Session::start(sp);
    let mut phase = 0;
    let mut seen_up = 0;
    loop {
        match next(&mut s).await {
            Event::Probed(_) => s.begin(&path, None, None),
            Event::Progress(p) => match phase {
                0 if p.workers == 2 => {
                    assert_eq!(p.limited_by, LimitedBy::UserSetting);
                    s.set_connections(6);
                    phase = 1;
                }
                1 => {
                    assert!(p.workers <= 6, "{} workers after raising to 6", p.workers);
                    seen_up = seen_up.max(p.workers);
                    if p.workers == 6 {
                        s.set_connections(1);
                        phase = 2;
                    }
                }
                2 if p.workers <= 1 => {
                    assert_eq!(p.cap, 1);
                    s.cancel();
                    phase = 3;
                }
                _ => {}
            },
            Event::Stopped { .. } if phase == 3 => break,
            ev if ev.is_terminal() => panic!("ended early in phase {phase}: {ev:?}"),
            _ => {}
        }
    }
    assert_eq!(seen_up, 6);
}

#[tokio::test(flavor = "multi_thread")]
async fn a_learned_host_cap_is_reported_as_the_limit() {
    let addr = start(ServerConfig { rate_per_conn: Some(4 << 20), ..Default::default() }).await;
    let path = partial("hostcap");
    let mut sp = spec(format!("http://{addr}/gen/{}.bin", 32u64 << 20));
    sp.connections = 8;
    let mut s = Session::start(sp);
    let mut checked = false;
    loop {
        match next(&mut s).await {
            Event::Probed(_) => s.begin(&path, Some(3), None),
            Event::Progress(p) => {
                assert!(p.cap <= 3);
                if p.cap == 3 {
                    assert_eq!(p.limited_by, LimitedBy::LearnedHostCap);
                    checked = true;
                }
            }
            Event::Done { .. } => break,
            ev if ev.is_terminal() => panic!("{ev:?}"),
            _ => {}
        }
    }
    assert!(checked);
}

#[tokio::test(flavor = "multi_thread")]
async fn a_server_without_range_streams_once() {
    let addr = start(ServerConfig { no_ranges: true, ..Default::default() }).await;
    let path = partial("norange");
    let size = 4 * 1024 * 1024 + 7;
    let mut s = Session::start(spec(format!("http://{addr}/gen/{size}.bin")));
    loop {
        match next(&mut s).await {
            Event::Probed(p) => {
                assert!(!p.ranges);
                s.begin(&path, None, None)
            }
            Event::Progress(p) => assert!(p.workers <= 1),
            Event::Done { bytes, stats } => {
                assert_eq!(bytes, size);
                assert_eq!(stats.pieces_final, 1);
                break;
            }
            ev if ev.is_terminal() => panic!("{ev:?}"),
            _ => {}
        }
    }
    assert_eq!(bench_server::hex(&sha2::Sha256::digest(std::fs::read(&path).unwrap())), bench_server::sha256_hex(size));
}

#[tokio::test(flavor = "multi_thread")]
async fn a_server_that_keeps_cutting_a_single_stream_is_truncated() {
    let addr = start(ServerConfig { no_ranges: true, drop_after: Some(1 << 20), ..Default::default() }).await;
    let path = partial("truncated");
    let mut sp = spec(format!("http://{addr}/gen/{}.bin", 4u64 << 20));
    sp.max_attempts = 2;
    let mut s = Session::start(sp);
    loop {
        match next(&mut s).await {
            Event::Probed(_) => s.begin(&path, None, None),
            Event::Failed { kind, .. } => {
                assert_eq!(kind, FailureKind::Truncated);
                break;
            }
            ev if ev.is_terminal() => panic!("{ev:?}"),
            _ => {}
        }
    }
}

/// Every answer is cut short, but each one brings bytes: that must never use
/// up a piece's attempts (at most 10 here, and this takes at least 16).
#[tokio::test(flavor = "multi_thread")]
async fn a_server_that_keeps_cutting_connections_still_delivers() {
    let size = 4u64 << 20;
    // Paced, or the server drops everything it hasn't sent yet at the cut.
    let addr = start(ServerConfig { drop_after: Some(256 << 10), rate_per_conn: Some(4 << 20), ..Default::default() }).await;
    let path = partial("cuts");
    let mut sp = spec(format!("http://{addr}/gen/{size}.bin"));
    sp.connections = 1;
    sp.max_attempts = 2;
    let mut s = Session::start(sp);
    loop {
        match next(&mut s).await {
            Event::Probed(_) => s.begin(&path, None, None),
            Event::Done { .. } => break,
            ev if ev.is_terminal() => panic!("{ev:?}"),
            _ => {}
        }
    }
    assert_eq!(bench_server::hex(&sha2::Sha256::digest(std::fs::read(&path).unwrap())), bench_server::sha256_hex(size));
}
