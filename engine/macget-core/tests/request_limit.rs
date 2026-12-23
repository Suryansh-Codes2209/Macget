//! Servers that limit how often a client may ask, not how many connections it
//! has (proof.ovh.net: ~4 requests, then 429 with `Retry-After: 10`). Every
//! request the engine saves there is a wait saved.

use std::sync::atomic::Ordering;
use std::sync::Arc;
use std::time::{Duration, Instant};

use bench_server::{hex, ServerConfig};
use macget_core::engine::{download, Options, Report};
use macget_core::net::HttpMode;
use sha2::{Digest, Sha256};

const MIB: u64 = 1 << 20;

struct Run {
    report: Report,
    took: Duration,
    gets: usize,
    refused: usize,
}

async fn run(name: &str, cfg: ServerConfig, size: u64, set: impl FnOnce(&mut Options)) -> Run {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let (gets, refused, h2) = (cfg.get_requests.clone(), cfg.refused.clone(), cfg.h2);
    tokio::spawn(bench_server::serve(listener, Arc::new(cfg)));
    let dir = std::env::temp_dir().join(format!("macget-reqlimit-{}-{name}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let mut o = Options::new(format!("http://{addr}/gen/{size}.bin"), dir.join("out.bin"));
    o.stagger = Duration::from_millis(5);
    if h2 {
        o.http = HttpMode::H2Plain;
    }
    set(&mut o);
    let t = Instant::now();
    let report = download(o).await.unwrap();
    let took = t.elapsed();
    let sha = hex(&Sha256::digest(std::fs::read(dir.join("out.bin")).unwrap()));
    std::fs::remove_dir_all(&dir).unwrap();
    assert_eq!(sha, bench_server::sha256_hex(size));
    let r = Run { report, took, gets: gets.load(Ordering::SeqCst), refused: refused.load(Ordering::SeqCst) };
    eprintln!("{name}: {:?}, {} GETs, {} refused, {} splits", r.took, r.gets, r.refused, r.report.splits);
    r
}

fn limited(max: usize, secs: u64) -> Option<(usize, Duration)> {
    Some((max, Duration::from_secs(secs)))
}

#[tokio::test(flavor = "multi_thread")]
async fn one_connection_asks_once() {
    let r = run("one", ServerConfig { max_requests: limited(4, 3), ..Default::default() }, 64 * MIB + 5, |o| o.connections = 1).await;
    assert_eq!((r.gets, r.refused), (1, 0));
}

/// The probe used up the allowance, so the first workers are refused. The one
/// that stays then asks for all of the file, not for its first piece.
#[tokio::test(flavor = "multi_thread")]
async fn a_refused_worker_asks_for_everything_left() {
    let r = run("refused", ServerConfig { max_requests: limited(1, 2), ..Default::default() }, 64 * MIB + 5, |o| o.connections = 4).await;
    assert_eq!(r.gets, 1);
}

/// The requests that got through carry on past their own piece, so nothing
/// waits for the server to allow another one.
#[tokio::test(flavor = "multi_thread")]
async fn a_running_stream_takes_over_what_others_may_not_ask_for() {
    let cfg = ServerConfig { max_requests: limited(4, 10), rate_per_conn: Some(16 * MIB), h2: true, ..Default::default() };
    let r = run("lead", cfg, 48 * MIB + 5, |o| o.connections = 8).await;
    assert!(r.refused > 0, "the limit must have been met");
    assert!(r.took < Duration::from_secs(8), "waited for the server: {:?}", r.took);
}

/// A split leaves the running stream alone: one new request, not two.
#[tokio::test(flavor = "multi_thread")]
async fn an_http2_split_costs_one_request() {
    let cfg = ServerConfig { rate_per_conn: Some(8 * MIB), h2: true, ..Default::default() };
    let r = run("split", cfg, 76 * MIB + 5, |o| o.connections = 8).await;
    assert!(r.report.splits > 0, "expected endgame splits");
    assert_eq!(r.gets as u64, r.report.pieces_planned as u64 + r.report.splits);
}

/// Splits race the running workers for the bytes in between. Many short runs
/// with small writes; `run` compares the whole file each time.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn splits_never_damage_the_file() {
    for i in 0..12u64 {
        let cfg = ServerConfig { rate_per_conn: Some((3 + i) * 4 * MIB), h2: i % 3 != 0, ..Default::default() };
        run(&format!("race{i}"), cfg, 20 * MIB + 977 * i, |o| {
            o.connections = 16;
            o.write_buf = 64 << 10;
        })
        .await;
    }
}
